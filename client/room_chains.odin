package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"

// Sender chains in encrypted rooms (protocol 19, e2ee-design.md 6.3-6.6, 7.2, 7.3): sealed room
// messages, the SenderKey distributions that carry each chain to the room's members, fetching
// them again, and key requests. Protocol 20 (design 6.6): Full history rooms forward older
// chains to new members as RoomKeyForward envelopes.
//
// Rules:
//
// - Only the verified member log (room_log.odin) decides who gets keys: a distribution is
//   sealed to every device of every member that counts in the log at the current epoch and that
//   this profile does not know as removed (protocol 55, room_devices.odin), each to the
//   encryption key the client pinned (E1), the sender's own included. A device whose key cannot
//   be used gets no wrap and can ask for the chain later.
// - A chain belongs to one device (protocol 55, D42): every envelope of it names that device under
//   the signature of whoever sealed it, and the reader compares it with the device that signed the
//   message. Before a message has opened, a difference only drops the envelope (as a wrong key
//   does, below); afterwards nobody else can write on the chain. A device writes only in epochs in
//   which the log had it: a message from any other is not shown (NotInLog).
// - Every envelope names the hash of the log entry of its epoch (D35). Another one than this
//   client was shown, by a device in good standing, fails the room; by a removed device it only
//   costs that envelope.
// - A removed device that this profile hears of (D34) has the chain, so the next message starts a
//   new one at once, without a wrap for it, in the same epoch. When the log goes on without
//   recording the removal, nothing is sent and no key given out until it does
//   (State_roomLogWaitsForRemoval).
// - A large distribution is sealed on a thread (key_sealing.odin) and goes up in parts
//   (envelope_upload.odin). Its result is used only when the room is still as it was.
// - Sending: a chain is started lazily per room and epoch on the first send, distributed, and
//   used only once the server stored the distribution (its ServerRoomKeyEnvelope echo); until
//   then the message waits in RoomChainRoom.queued ("Setting up encryption…", design 7.2). A
//   chain ends with its epoch, after SENDER_CHAIN_MAX_MESSAGES messages or
//   SENDER_CHAIN_MAX_AGE (SenderChain_needsReplacement), and with the session that started it
//   when its distribution was not acknowledged.
// - A message index is never used twice: the sending side of a chain lives only in memory and
//   every run of the client starts new chains, so a crash, a restart, or a copy of the profile
//   running elsewhere can never seal two messages under one index (design 6.3, the E0 review).
//   The server refuses a reused (sender, chain, index) as well. Its start key is kept like any
//   received chain, so the sender reads its own messages after a restart.
// - A refused message (protocol 42, #137: the refusal names it). "Room key is out of date": the
//   epoch moved on at the server, which refuses every later message of that epoch too. The
//   message and those later ones go back to the front of the queue, the log is fetched, and a
//   new chain in the new epoch sends them again; their own refusals find nothing in flight.
//   Every other refusal gives that one message back to the draft with its files; the others stay
//   in flight. The chain goes on too, unless the server calls the message a duplicate: then its
//   count of used positions cannot be trusted and the next message starts a new chain. A refusal
//   that names no message can only be a key envelope's: it concerns what is queued in the rooms
//   whose chain is being distributed, and never a message in flight.
// - A refused key (protocol 49, seal_refused.odin): the server stores no envelope with a wrap for
//   an outdated key and names the accounts (State_roomChainsSealRefused). Their bundles are
//   fetched and the same chain is sealed again: no message was sent on it yet. An account named
//   SEAL_TRIES_MAX times gets no wrap in the next one and asks for the chain later, so one
//   member cannot stop a room. Of this account only the other devices are left out that way. This
//   one always gets a wrap: the queue waits for its own copy to come back. While the server still
//   refuses its key (a copy of the profile keeps publishing another key), the chain waits until
//   this profile's bundle may go out again, at most ROOM_OWN_KEY_WAITS_MAX times, and then the
//   queue goes back to the draft. An answer to a key request or a forward is tried SEAL_TRIES_MAX
//   times, then dropped: its requester asks again.
// - A refused device (ROOM_DEVICE_UNKNOWN_MESSAGE): the server's log does not have this device at
//   its head. The log is fetched, and the message goes out once more when it has grown.
// - Receiving: a distribution is opened only when the verified log shows its sender as a member
//   and the chain's device as one of theirs at its epoch, when a device of that account signed it
//   (State_senderDevices; one that is not known yet waits for the account's lists), and with this
//   profile's encryption key; its chain key goes into the key store (a cache, format 4). A failure
//   is dropped and never retried.
// - Checking a key (protocol 34, #78, design 6.6): a chain someone else sent is kept unchecked
//   (KeyStoreRoomChain.unchecked, in memory only, never written to the file) until a message
//   of the chain opens with it, after its signature verified against the sender's pin as
//   always; then it is kept like any other. A key whose message fails the AEAD, or whose start
//   is past the message's index, is dropped and its envelope rejected
//   (ClientRejectRoomKeyEnvelope: the server takes this device's key off its wraps, so the next
//   copy is stored), and so is an envelope addressed to this device that does not open or that it
//   may not take. (Not one whose wrap names a key of this account that this profile does not
//   have, protocol 49: another device may have that key. The chain is only asked for.) The
//   message waits for another copy: after ROOM_CHAIN_RETRY_DELAYS_MS the
//   room's envelopes are fetched and the chain requested again, at most ROOM_CHAIN_RETRIES_MAX
//   times per chain and session, and at most ROOM_CHAIN_REJECTS_MAX rejects per chain go out,
//   so a hostile member cannot make the client loop. A rejected envelope is never opened
//   again, and a reject is logged (stderr, no key material), never reported to anyone.
// - Opening a message: decode, the chain from the key store, the message key at its index,
//   the signature against the sender's pin, the message's commitment to its key (version 2,
//   protocol 49), then the body. A missing chain waits ("Waiting for
//   this message's key from <sender>"): the client fetches its envelopes once per session and
//   then asks the sender (ClientRequestRoomKey). Every other failure is final, shown ("This
//   message could not be decrypted"), and never retried with other keys. A later message with
//   the same sender and client message ID, or the same chain index, is a replay.
// - A key request comes from one device and is answered for that device alone, never for one that
//   this profile knows as removed (State_roomChainsMayAnswer).
// - From join rooms: a key request is answered only by the chain's sender, on any of its devices,
//   and only when the log had the requesting device as a member's at that epoch, so nobody gets a
//   chain from before they joined. The account's own other devices get every chain as soon as they
//   count. Forwards are never sent, and never accepted.
// - Full history rooms (the VERIFIED log's historyVisibility decides, never the server's
//   flag): the member who signs an Add forwards every chain it holds from before the addition
//   to the newcomer once the Add verifies, one envelope per chain, the newest first and a few in
//   each frame (State_roomChainsForwardHistory, #79); and any member answers a key request (the
//   server relays it to every member) for any chain it holds, when the requester is a current
//   member of its verified log. An own chain goes as a SenderKey re-seal, anyone else's as a
//   RoomKeyForward (one member's devices, whose account key must be the identity the log names).
//   The server keeps the first copy per chain and device. A forward is accepted only in a Full
//   history room, from a forwarder who was a member at the same time as this account, for a chain
//   whose sender was a member of its epoch, signed by a device of the forwarder. Messages still
//   verify against their real senders, so a forwarder can give access but never forge. A chain no
//   online member holds keeps waiting; the requests go out again when a member of the room comes
//   online.
// - Once per frame (#79, State_roomChainsReopenDue and State_roomChainsFinishFrame): a newcomer
//   gets thousands of chains one by one, so what each of them would repeat is only noted when it
//   comes: looking at the waiting messages again, which checks a signature for each, and writing
//   the key store, which holds every chain. A crash before the write loses chains whose keys came
//   from the server, and nothing else: what they opened is in the message cache, and for the next
//   message without a key the client fetches the room's envelopes, which the server still has, and
//   checks them anew. The write was never finished before the message showed: another thread does
//   it. A chain of this client's own is written at once, before anything goes out with it
//   (State_roomChainsStartChain). While the older chains still come live, a newcomer neither
//   fetches the room's envelopes nor asks the members (ROOM_CHAIN_HISTORY_QUIET_MS), which would
//   bring them twice.
// - Plaintext is never logged, and wiped from memory when it is freed.

ROOM_WAITING_FOR_KEY_FORMAT :: "Waiting for this message's key from %s"
// The client gave up on its chain (message_sync.odin). A key that comes late still opens it.
// Protocol 55: State_roomKeyNeverComes.
ROOM_BEFORE_DEVICE_TEXT :: "This message is from before this computer was on this account."
ROOM_KEY_NEVER_CAME_TEXT :: "You can't read this message. Its key never reached this device."
ROOM_NOT_A_LOG_MEMBER_NOTE :: "You are not a member of this room's member list"
ROOM_NO_ENCRYPTION_KEY_NOTE :: "This profile has no valid encryption key"
ROOM_KEY_LEFT_OUT_FORMAT ::
	"%s cannot read new messages in this room yet. Their encryption key could not be used."
ROOM_KEY_LEFT_OUT_NAMES_MAX :: 3
ROOM_OWN_KEY_REFUSED_TEXT ::
	"Not sent: the server keeps refusing your encryption keys. This can happen while one of your " +
	"computers gets new ones. Try again in a minute."
// How often one chain waits for this account's own key (State_e2eePublishLater).
ROOM_OWN_KEY_WAITS_MAX :: 2
// After this many envelopes for one chain an account is left out the first time it is named, so
// a server that names another one each time does not get SEAL_TRIES_MAX tries for each.
ROOM_CHAIN_DISTRIBUTION_SEALS_MAX :: 3 * common.SEAL_TRIES_MAX

// Every room message must be signed by its sender (#90): one whose signature was not verified
// against the sender's pin (or this profile's own key, or for a sealed message the identity
// the verified log names) is Hidden and never shown. Failed is shown ("This message could not
// be decrypted") only for a sealed message whose signature verified.
RoomMessageProtection :: enum u8 {
	Plain, // An unencrypted room's message, its signature verified (protocol 22)
	// Waiting for the log (wait Log), the chain's key (wait Key) or the sender's pin (wait
	// Sender); just merged and not looked at yet (wait None). Never shown with its content.
	Pending,
	Encrypted, // Opened and verified
	Failed, // Final, its signature verified: failure says why
	Hidden, // Final and not shown: failure says why
}

RoomMessageWait :: enum u8 {
	None,
	Log, // The verified log has not reached the message's epoch yet
	Key, // No chain key for it yet
	Sender, // A plaintext message whose sender's identity key is being fetched
	Cache, // It did not open, but the message cache's file, which is being read, may have it
	// Protocol 54: the server was asked for the device that signed it, or for a list it names
	Device,
}

RoomMessageFailure :: enum u8 {
	None,
	Sealed, // The sealed message did not decode, verify or open (sealedError)
	NotSealed, // Plaintext in an encrypted room
	NotMember, // The sender was not a member of the message's epoch
	BadIndex, // The index is before the chain's start or past its end
	LogFailed, // The room's member log failed verification
	Replayed, // A copy of an earlier message
	// Protocol 22: a plaintext message without a signature or client message ID, one whose
	// signature does not verify against the pin, and one whose sender has no key to check.
	Unsigned,
	BadSignature,
	NoKey,
	// Protocol 54: by a device that is not one of the sender's, as far as anybody can tell.
	Device,
	// Protocol 55: by a device that the member log did not have as active at the message's epoch.
	NotInLog,
}

RoomMessageSecurity :: struct {
	protection:  RoomMessageProtection,
	wait:        RoomMessageWait,
	failure:     RoomMessageFailure,
	sealedError: common.E2EEError,
	// The chain position, once decoded.
	header:      common.RoomMessageHeader,
	// Protocol 54: what the row says of the device that signed it (message_devices.odin).
	device:      MessageDeviceView,
}

// A cached room message: the stored message (content holds the opened text of a sealed one,
// wiped before it is freed) and what the client concluded about it.
RoomMessageEntry :: struct {
	using message: common.StoredChatMessage,
	security:      RoomMessageSecurity,
	// Protocol 27 (attachments.odin): the files the client checked, and whether a sealed
	// message's attachment list was changed on the server.
	files:         [dynamic]MessageFile,
	filesChanged:  bool,
	// It came as it was sent, and not with a page (messageDeviceSettle).
	isLive:        bool,
	// Protocol 30 (message_edits.odin): the latest edit shown, the tombstone's verdict and the
	// cached edit list.
	edit:          MessageEditView,
	using cached:  MessageCacheEntryView,
}

RoomMessageEntry_deinit :: proc(entry: ^RoomMessageEntry) {
	common.StoredChatMessage_deinit(&entry.message)
	MessageFiles_deinit(&entry.files)
	MessageEditView_deinit(&entry.edit)
	entry^ = {}
}

// ── State ────────────────────────────────────────────────────────

RoomChainDistribution :: enum u8 {
	None, // Not sent for the current chain
	Sealing, // Being sealed on a thread (key_sealing.odin)
	Sent, // Sent; the server's echo has not arrived
	Stored, // The server stored it: messages may use the chain
}

// A message waiting for the chain: its text (owned, wiped) and (protocol 27) the files it
// lists, sealed inside it (owned: names and media types; the file keys are wiped).
//
// #76 M2: an edit of message editMessageID (its client message ID editOriginal) waits in the
// same queue and takes the chain's next index like a message; it has no files. forge (a test
// hook for the live proof) spoils its seal so the server refuses it.
RoomChainQueued :: struct {
	content:       string,
	attachments:   [dynamic]common.SealedAttachment,
	editMessageID: int,
	editOriginal:  common.ClientMessageID,
	forge:         bool,
}

RoomChainQueued_deinit :: proc(item: ^RoomChainQueued) {
	wipeString(item.content)
	delete(item.content)
	sealedAttachments_deinit(&item.attachments)
	item^ = {}
}

// Owned copies of borrowed sealed entries (nil for none).
sealedAttachments_clone :: proc(
	entries: []common.SealedAttachment,
) -> [dynamic]common.SealedAttachment {
	if len(entries) == 0 {
		return nil
	}
	cloned := make([dynamic]common.SealedAttachment, 0, len(entries))
	for entry in entries {
		copied := entry
		copied.name = strings.clone(entry.name)
		copied.mediaType = strings.clone(entry.mediaType)
		append(&cloned, copied)
	}
	return cloned
}

sealedAttachments_deinit :: proc(entries: ^[dynamic]common.SealedAttachment) {
	for &entry in entries {
		crypto.zero_explicit(&entry.key, size_of(entry.key))
		common.wipeAndDeleteString(&entry.name)
		delete(entry.mediaType)
	}
	delete(entries^)
	entries^ = nil
}

RoomChainInFlight :: struct {
	clientMessageID: common.ClientMessageID,
	epoch:           int, // the room key it was sealed with
	chainID:         common.ChainID, // the chain it was sealed on
	newestKnownID:   int, // SentMessage.newestKnownID, for when the connection ends
	using item:      RoomChainQueued,
}

RoomChainRef :: struct {
	epoch:        int,
	senderUserID: int,
	chainID:      common.ChainID,
}

// A chain to seal to one requester: an answer to a key request, or (Full history) one chain
// the inviter forwards to a newcomer. senderUserID is the chain's sender. requesterDevice is the
// one that asked (protocol 55); zeros are all devices of a newcomer.
RoomChainAnswer :: struct {
	epoch:           int,
	senderUserID:    int,
	chainID:         common.ChainID,
	requesterUserID: int,
	requesterDevice: common.DevicePublicKeyBytes,
}

// #78: an answer sent this session and when. The same answer goes again only after
// ROOM_CHAIN_REANSWER_MS, so a requester that rejected a bad copy can get a good one.
//
// Protocol 49: sent while the server may still refuse it (it acknowledges none), refused while it
// waits to be sealed again, and seals counts how often it was sealed for one request. answer always
// names one device, also when an envelope was for several.
RoomChainAnswered :: struct {
	answer:  RoomChainAnswer,
	atMS:    i64,
	sent:    bool,
	refused: bool,
	seals:   int,
}

// #78: what this session did about one chain whose copies did not check: how many envelopes
// it rejected and how many times it fetched and asked again, and when it next asks (0: no
// retry waiting).
RoomChainRetry :: struct {
	ref:     RoomChainRef,
	rejects: int,
	retries: int,
	dueMS:   i64,
}

// Bounds on what one chain's bad copies make the client do per session (#78).
ROOM_CHAIN_REJECTS_MAX :: 4
ROOM_CHAIN_RETRIES_MAX :: 3
ROOM_CHAIN_RETRY_DELAYS_MS := [ROOM_CHAIN_RETRIES_MAX]i64{2_000, 8_000, 30_000}
ROOM_CHAIN_REANSWER_MS :: 1_500
// How many key requests of one room wait for a key or the log.
ROOM_CHAIN_PENDING_ANSWERS_MAX :: 256

// How many forwards all rooms together seal in one frame (about 0.25 ms each), and how soon the
// window comes back for the next ones when nothing else wakes it.
ROOM_CHAIN_FORWARDS_PER_FRAME :: 16
ROOM_CHAIN_FORWARDS_WAIT_MS :: 5

// A newcomer who is online gets the chains from before they came one by one (#79). While they come,
// the client neither fetches the room's envelopes nor asks the members, which would bring the same
// chains again. It does both when no new one came for ROOM_CHAIN_HISTORY_QUIET_MS.
//
// The bound that holds whatever the other members send: ROOM_CHAIN_HISTORY_WAIT_MAX_MS after the
// first time that something waited for a key, the client waits for them no more in this session,
// and a fetch runs to its end. A pause gives none of that time back. Only a new connection, or a
// member log in which this account was removed and added again, starts it anew.
ROOM_CHAIN_HISTORY_QUIET_MS :: 500
ROOM_CHAIN_HISTORY_WAIT_MAX_MS :: 30_000

// The chains that this account still has to forward to somebody it added (#79), the next one last.
// They stay when the connection is lost and go on with the next one. When the client ends they are
// gone: the newcomer asks the members for every chain that a message needs and that did not come,
// and asks again whenever a member comes online (State_roomChainsMemberOnline).
RoomChainForwards :: struct {
	newcomerUserID: int,
	sinceMS:        i64,
	refs:           [dynamic]RoomChainRef,
}

// How often the server refused a wrap for userID's key in the current chain's distribution.
// leftOut: the next envelopes have none for it.
RoomChainKeyRefusal :: struct {
	userID:  int,
	count:   int,
	leftOut: bool,
}

RoomChainRoom :: struct {
	roomID:           int,
	// The chain this session sends with (never stored, see the top of this file).
	sending:          common.SenderChain,
	hasSending:       bool,
	sendingEpoch:     int,
	// Protocol 55: State_roomLogKnownRemovals when it was made. A removed device has the chain.
	sendingRemovals:  int,
	distribution:     RoomChainDistribution,
	// Protocol 49, all about the current chain's distribution: how often it was sealed and to
	// whom the last time, and the accounts whose keys the server refused.
	distributionSeals: int,
	sealedTo:         [dynamic]int,
	sealedToOwnOthers: bool, // Protocol 55: to other devices of this account too
	refusals:         [dynamic]RoomChainKeyRefusal,
	// This account's own key is still refused: when the chain is sealed again (0 when it does
	// not wait for that), and how often it waited.
	ownKeyDueMS:      i64,
	ownKeyWaits:      int,
	// Who got no wrap after a refusal, shown once the queue went out (owned, or "").
	leftOutNote:      string,
	// Messages waiting for the chain (owned, wiped), oldest first, and the ones sent whose
	// echo has not arrived.
	queued:           [dynamic]RoomChainQueued,
	inFlight:         [dynamic]RoomChainInFlight,
	// How often the queue was given back (State_roomChainsRefuseQueue), so a send can tell
	// that it happened to its own message.
	givenBack:        int,
	// Protocol 55: the version of the member log at which the server last said that this device is
	// not in it (State_roomChainsDeviceRefused); 0: it did not.
	deviceRefusedAt:  int,
	// This session's fetch of the room's envelopes, and the chains it asked senders for.
	keysFetching:     bool,
	keysFetched:      bool,
	requested:        [dynamic]RoomChainRef,
	// Envelopes that arrived before the verified log reached their epoch, or before the device that
	// signed them was known (owned).
	pendingEnvelopes: [dynamic]common.RoomKeyEnvelope,
	// Key requests waiting for the requester's key or the verified log, and the ones answered this
	// session.
	pendingAnswers:   [dynamic]RoomChainAnswer,
	answered:         [dynamic]RoomChainAnswered,
	// #79: whose turn is next is forwardTurn.
	forwards:         [dynamic]RoomChainForwards,
	forwardTurn:      int,
	// The waiting messages are looked at again at the end of the frame.
	reopenDue:        bool,
	// #79 (State_roomChainsHistoryComes): when a live envelope last brought a chain from before
	// this account came, when something first waited for a key and in which membership, and whether
	// State_roomChainsFollowUp has something to ask when they end.
	historyLiveMS:      i64,
	historyWaitMS:      i64,
	historyJoinedEpoch: int,
	historyFollowUp:    bool,
	// The last envelope of the fetch that stopped for them, which goes on there; 0: at the start.
	fetchResumeID:      int,
	// #78: envelopes this session rejected (never opened again), and the chains it retries.
	rejectedEnvelopes: [dynamic]int,
	retries:          [dynamic]RoomChainRetry,
	// #285: the pause after the server refused the chain's distribution or the fetch of the
	// room's envelopes, then State_roomChainsTick goes on.
	setupRetry:       E2EERetry,
}

RoomChainRoom_dropSending :: proc(room: ^RoomChainRoom) {
	common.SenderChain_wipe(&room.sending)
	room.hasSending = false
	room.sendingEpoch = 0
	room.sendingRemovals = 0
	room.distribution = .None
	room.distributionSeals = 0
	clear(&room.sealedTo)
	room.sealedToOwnOthers = false
	clear(&room.refusals)
	room.ownKeyDueMS = 0
	room.ownKeyWaits = 0
	delete(room.leftOutNote)
	room.leftOutNote = ""
}

// userID's key was refused once more. The result is valid until the next one is added.
@(private = "file")
RoomChainRoom_countRefusal :: proc(room: ^RoomChainRoom, userID: int) -> ^RoomChainKeyRefusal {
	for &refusal in room.refusals {
		if refusal.userID == userID {
			refusal.count += 1
			return &refusal
		}
	}
	append(&room.refusals, RoomChainKeyRefusal{userID = userID, count = 1})
	return &room.refusals[len(room.refusals) - 1]
}

// Adds answer to the ones waiting for its requester's key or for the room's log, once: a requester
// may ask again before they are here.
RoomChainRoom_addPendingAnswer :: proc(room: ^RoomChainRoom, answer: RoomChainAnswer) {
	if len(room.pendingAnswers) < ROOM_CHAIN_PENDING_ANSWERS_MAX &&
	   !slice.contains(room.pendingAnswers[:], answer) {
		append(&room.pendingAnswers, answer)
	}
}

RoomChainRoom_clearInFlight :: proc(room: ^RoomChainRoom) {
	for &entry in room.inFlight {
		RoomChainQueued_deinit(&entry.item)
	}
	clear(&room.inFlight)
}

RoomChainRoom_deinit :: proc(room: ^RoomChainRoom) {
	RoomChainRoom_dropSending(room)
	for &item in room.queued {
		RoomChainQueued_deinit(&item)
	}
	delete(room.queued)
	RoomChainRoom_clearInFlight(room)
	delete(room.inFlight)
	delete(room.requested)
	for &envelope in room.pendingEnvelopes {
		common.RoomKeyEnvelope_deinit(&envelope)
	}
	delete(room.pendingEnvelopes)
	delete(room.pendingAnswers)
	delete(room.answered)
	RoomChainRoom_dropForwards(room)
	delete(room.forwards)
	delete(room.rejectedEnvelopes)
	delete(room.retries)
	delete(room.sealedTo)
	delete(room.refusals)
	room^ = {}
}

ServerRoomChains :: struct {
	serverID: int,
	rooms:    [dynamic]RoomChainRoom,
}

ServerRoomChains_deinit :: proc(chains: ^ServerRoomChains) {
	for &room in chains.rooms {
		RoomChainRoom_deinit(&room)
	}
	delete(chains.rooms)
	chains^ = {}
}

State_roomChainsDeinit :: proc(state: ^State) {
	for &chains in state.roomChains {
		ServerRoomChains_deinit(&chains)
	}
	delete(state.roomChains)
	state.roomChains = nil
	delete(state.roomChainNotes)
	state.roomChainNotes = nil
}

State_removeServerRoomChains :: proc(state: ^State, serverID: int) {
	for index in 0 ..< len(state.roomChains) {
		if state.roomChains[index].serverID == serverID {
			ServerRoomChains_deinit(&state.roomChains[index])
			ordered_remove(&state.roomChains, index)
			return
		}
	}
}

State_findRoomChains :: proc(state: ^State, serverID, roomID: int) -> ^RoomChainRoom {
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			if room.roomID == roomID {
				return &room
			}
		}
	}
	return nil
}

// The room's chain state, created when missing. Valid until the next room is added.
State_roomChainRoom :: proc(state: ^State, serverID, roomID: int) -> ^RoomChainRoom {
	if room := State_findRoomChains(state, serverID, roomID); room != nil {
		return room
	}
	for &chains in state.roomChains {
		if chains.serverID == serverID {
			// A room holds the chain key this session sends with (#197).
			common.appendWiping(&chains.rooms, RoomChainRoom{roomID = roomID})
			return &chains.rooms[len(chains.rooms) - 1]
		}
	}
	append(&state.roomChains, ServerRoomChains{serverID = serverID})
	chains := &state.roomChains[len(state.roomChains) - 1]
	append(&chains.rooms, RoomChainRoom{roomID = roomID})
	return &chains.rooms[0]
}

// ── Notes for the headless harness ────────────────────────────────

// Changes that happen after the event or command that caused them, recorded only while
// State.recordRoomChainNotes is set so the harness can print them.
RoomChainNoteKind :: enum u8 {
	Opened, // messageID waited and is now opened or settled
	Key, // An envelope was handled: outcome says how
	Answered, // A key request was answered (or refused: outcome)
	QueueSent, // count queued messages went out
	QueueRefused, // Queued messages went back into the draft (reason in the chat status)
}

RoomChainKeyOutcome :: enum u8 {
	Stored,
	Duplicate,
	NotForMe, // No wrap for this account
	Pending, // Waiting for the verified log to reach its epoch, or for the device that signed it
	NotMember, // The sender was not a member of the epoch, or the chain's device not in the log
	Failed, // Did not open (error)
	Refused, // A key request that is not answered
	// Protocol 20.
	NotAllowed, // A forward in a room without Full history, or from a forwarder who may not
	NotHeld, // A key request (Full history) for a chain this profile does not hold
	// Protocol 34 (#78).
	Unchecked, // Kept until a message of the chain opens with it
	Rejected, // Its key did not open the chain's message: dropped, the envelope rejected
	// Protocol 49: its wrap names a key of this account that this profile does not have. Kept at
	// the server; the chain is asked for.
	UnknownKey,
}

RoomChainNote :: struct {
	kind:      RoomChainNoteKind,
	serverID:  int,
	roomID:    int,
	messageID: int,
	count:     int,
	ref:       RoomChainRef,
	peerID:    int, // Answered: the requester
	outcome:   RoomChainKeyOutcome,
	error:     common.E2EEError,
	// Key: the envelope's forwarder; Answered: this account when it forwarded (0: SenderKey).
	forwarderID: int,
}

@(private = "file")
State_roomChainNote :: proc(state: ^State, note: RoomChainNote) {
	if state.recordRoomChainNotes {
		append(&state.roomChainNotes, note)
	}
}

// ── Sending through the transport ─────────────────────────────────

RoomChainRequestKind :: enum u8 {
	SealedMessage,
	KeyEnvelope,
	FetchKeys,
	RequestKey,
	SealedEdit, // #76 M2: ClientEditRoomMessage with sealed bytes
	RejectEnvelope, // Protocol 34 (#78): ClientRejectRoomKeyEnvelope of envelopeID
}

RoomChainRequest :: struct {
	kind:            RoomChainRequestKind,
	roomID:          int,
	epoch:           int,
	// RequestKey: the chain's sender. KeyEnvelope: the chain's sender of a RoomKeyForward (0
	// for this account's own SenderKey envelope).
	senderUserID:    int,
	afterID:         int, // FetchKeys
	clientMessageID: common.ClientMessageID, // SealedMessage
	chainID:         common.ChainID, // KeyEnvelope, RequestKey
	// KeyEnvelope (protocol 55): the log's entry at epoch, and the chain's device.
	logHash:         common.RoomLogHash,
	deviceKey:       common.DevicePublicKeyBytes,
	bytes:           []u8, // SealedMessage, KeyEnvelope; borrowed for the call
	// SealedMessage (protocol 27): the outer list, blob IDs and stored sizes; borrowed.
	attachments:     []common.AttachmentRef,
	// SealedMessage, SealedEdit, KeyEnvelope: the device whose signature is in bytes.
	signer:          common.MessageSigner,
	// SealedEdit (#76 M2): the edited message and its client message ID; clientMessageID is
	// the edit's own.
	messageID:       int,
	originalID:      common.ClientMessageID,
	envelopeID:      int, // RejectEnvelope
}

RoomChainSendBridge :: #type proc(
	transport: ^ClientServerTransport,
	request: RoomChainRequest,
) -> bool

// Tests swap it under roomChainSendBridgeTestMutex.
roomChainSendBridge: RoomChainSendBridge = ClientServerTransport_sendRoomChainRequest

ClientServerTransport_sendRoomChainRequest :: proc(
	transport: ^ClientServerTransport,
	request: RoomChainRequest,
) -> bool {
	switch request.kind {
	case .SealedMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientChatMessage,
			common.ClientChatMessagePayload {
				roomId = request.roomID,
				clientMessageId = request.clientMessageID,
				sealed = request.bytes,
				attachments = attachmentRefsPayload(request.attachments),
				signer = request.signer,
			},
		)
	case .SealedEdit:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientEditRoomMessage,
			common.ClientEditRoomMessagePayload {
				roomId = request.roomID,
				messageId = request.messageID,
				originalClientMessageId = request.originalID,
				clientMessageId = request.clientMessageID,
				sealed = request.bytes,
				signer = request.signer,
			},
		)
	case .KeyEnvelope:
		return ClientServerTransport_sendKeyEnvelope(
			transport,
			common.ClientRoomKeyEnvelopePayload {
				roomId = request.roomID,
				epoch = request.epoch,
				chainId = request.chainID,
				envelope = request.bytes,
				senderId = request.senderUserID,
				logHash = request.logHash,
				deviceKey = request.deviceKey,
				signer = request.signer,
			},
		)
	case .FetchKeys:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientFetchRoomKeys,
			common.ClientFetchRoomKeysPayload {
				roomId = request.roomID,
				afterId = request.afterID,
			},
		)
	case .RequestKey:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientRequestRoomKey,
			common.ClientRequestRoomKeyPayload {
				roomId = request.roomID,
				epoch = request.epoch,
				senderId = request.senderUserID,
				chainId = request.chainID,
			},
		)
	case .RejectEnvelope:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientRejectRoomKeyEnvelope,
			common.ClientRejectRoomKeyEnvelopePayload{envelopeId = request.envelopeID},
		)
	}
	return false
}

// Sends one request; "" when it went out, else why not (temp).
@(private = "file")
State_sendRoomChainRequest :: proc(
	state: ^State,
	serverID: int,
	request: RoomChainRequest,
) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := roomChainSendBridge(transport, request)
	sendError := sent ? "" : strings.clone(transport.lastError, context.temp_allocator)
	ClientNetworkWorker_unlock(state.networkWorker)
	if sent {
		return ""
	}
	if len(sendError) > 0 {
		return sendError
	}
	return "Failed to send the encrypted room request"
}

// ── Keys ─────────────────────────────────────────────────────────

// The keys messages and distributions are opened and sealed with. Wipe with RoomChainKeys_wipe.
RoomChainKeys :: struct {
	ready:                   bool, // The server key is pinned and this account is signed in
	serverIdentityPublicKey: common.IdentityPublicKeyBytes,
	ownUserID:               int,
	ownIdentityPublicKey:    common.IdentityPublicKeyBytes,
	ownKeyPair:              common.EncryptionKeyPair,
	hasOwnKeyPair:           bool,
	// Protocol 40: opens version 2 envelopes (DirectOpenKeys.ownKEMKey).
	ownKEMKey:               ^mlkem.Decapsulation_Key,
	olderKeys:               []common.OpeningKey, // DirectOpenKeys.olderKeys
}

RoomChainKeys_wipe :: proc(keys: ^RoomChainKeys) {
	common.EncryptionKeyPair_wipe(&keys.ownKeyPair)
	keys^ = {}
}

State_roomChainKeys :: proc(state: ^State, serverID: int) -> (keys: RoomChainKeys) {
	direct := State_directOpenKeys(state, serverID)
	keys = RoomChainKeys {
		ready                   = direct.ready,
		serverIdentityPublicKey = direct.serverIdentityPublicKey,
		ownUserID               = direct.ownUserID,
		ownIdentityPublicKey    = direct.ownIdentityPublicKey,
		ownKeyPair              = direct.ownKeyPair,
		hasOwnKeyPair           = direct.hasOwnKeyPair,
		ownKEMKey               = direct.ownKEMKey,
		olderKeys               = direct.olderKeys,
	}
	direct.ownKeyPair = {}
	DirectOpenKeys_wipe(&direct)
	return
}

// A device as KeyStoreRoomChain.deviceKey has it: zeros for the account key itself, which every
// chain from before protocol 55 belongs to.
@(private = "file")
roomChainDevice :: proc(
	deviceKey: common.DevicePublicKeyBytes,
	accountKey: common.IdentityPublicKeyBytes,
) -> common.DevicePublicKeyBytes {
	return common.IdentityPublicKeyBytes(deviceKey) == accountKey ? {} : deviceKey
}

@(private = "file")
State_roomChainStore :: proc(state: ^State, serverID: int) -> ^KeyStore {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || e2ee == nil {
		return nil
	}
	return &e2ee.store
}

@(private = "file")
State_roomChainSaveStore :: proc(state: ^State, serverID: int) {
	if e2ee, ok := State_e2eeEnsureStore(state, serverID); ok && e2ee != nil {
		State_e2eeSaveStore(state, e2ee)
	}
}

// ── Opening messages ─────────────────────────────────────────────

// Opens or settles one cached message of roomID with keys. A sealed message that opens gets
// its text in entry.content; one that waits stays Pending with why.
State_roomOpenEntry :: proc(
	state: ^State,
	serverID, roomID: int,
	keys: RoomChainKeys,
	entry: ^RoomMessageEntry,
) {
	// Protocol 30 (D6, D7): a tombstone is shown as one whatever it held; nothing of it is
	// opened. Otherwise the latest edit is checked once the message itself is.
	if entry.deleted {
		entry.security = {protection = .Plain}
		if State_roomIsEncrypted(state, serverID, roomID) {
			entry.security = {protection = .Encrypted}
		}
		State_roomEntrySettleEdits(state, serverID, roomID, entry)
		return
	}
	// An encrypted room's message this profile has seen before (#85), whatever the page says.
	isCached := false
	if !State_roomIsEncrypted(state, serverID, roomID) {
		State_roomOpenEntryContent(state, serverID, roomID, keys, entry)
	} else if !State_messageCacheRoomEntry(state, serverID, roomID, entry) {
		opened: MessageCacheOpened
		defer MessageCacheOpened_wipe(&opened)
		State_roomOpenEntryContent(state, serverID, roomID, keys, entry, &opened)
		entry.signedWith = opened.identityKey
		State_messageCacheRoomOpened(state, serverID, roomID, entry, opened)
	} else {
		isCached = true
	}
	if entry.security.protection == .Encrypted {
		State_rememberName(state, serverID, .Direct, entry.senderId, entry.senderNickname)
		if room := State_knownRoom(state, serverID, roomID); room != nil {
			State_rememberName(state, serverID, .Room, roomID, room.name)
		}
	}
	#partial switch entry.security.protection {
	case .Plain, .Encrypted, .Failed:
		isHeard := entry.security.protection != .Failed
		ref := EarlyMessageRef {
			kind            = .Room,
			conversationID  = roomID,
			clientMessageID = entry.clientMessageId,
		}
		isEarly: bool
		if isCached {
			isEarly = State_messageIsEarly(state, serverID, entry.senderId, ref)
		} else {
			isEarly = State_messageWasChecked(
				state,
				serverID,
				entry.senderId,
				ref,
				entry.signer,
				entry.timestamp,
				entry.isLive,
				entry.security.device,
				isHeard,
			)
		}
		if isHeard && !isEarly && entry.security.device.state == .Current {
			State_contactHeard(state, serverID, entry.senderId, entry.timestamp)
		}
	}
	entry.earlierIdentity = State_messageSentEarlierIdentity(
		state,
		serverID,
		roomID,
		entry.senderId,
		entry.signedWith,
	)
	entry.isOwn = messageIsOwn(
		keys.ownUserID,
		keys.ownIdentityPublicKey,
		entry.senderId,
		entry.signedWith,
	)
	State_roomEntrySettleEdits(state, serverID, roomID, entry)
}

// The room's file was read: what was opened from the page before that is compared with it. isNew
// says that a key backup's messages came into it, so what did not open is looked for as well.
State_roomChainsCompareWithCache :: proc(state: ^State, serverID, roomID: int, isNew: bool) {
	cache := State_roomCache(state, serverID, roomID)
	if cache == nil {
		return
	}
	for &entry in cache.messages {
		wasEncrypted := entry.security.protection == .Encrypted
		if entry.deleted && isNew {
			State_roomEntrySettleEdits(state, serverID, roomID, &entry)
		}
		if entry.deleted || (!wasEncrypted && !isNew) {
			continue
		}
		isFound := State_messageCacheRoomEntry(state, serverID, roomID, &entry)
		if isFound && !entry.deleted && !isNew {
			State_roomEntryEditsRemembered(state, serverID, roomID, &entry)
		}
		if isFound && !entry.deleted && !wasEncrypted {
			entry.earlierIdentity = State_messageSentEarlierIdentity(
				state,
				serverID,
				roomID,
				entry.senderId,
				entry.signedWith,
			)
			State_roomChainNote(
				state,
				{kind = .Opened, serverID = serverID, roomID = roomID, messageID = entry.id},
			)
		}
		if isNew {
			MessageEditView_retryFailed(&entry.edit)
		}
		if isNew || (isFound && entry.deleted) {
			State_roomEntrySettleEdits(state, serverID, roomID, &entry)
		}
	}
}

// What a sealed message or edit is whose device, or a device list that it names, is not known here
// (protocol 55): whether to wait for that. The verified log, which has reached its epoch, is the
// better witness. A device that it did not have then never counts, whatever lists still come. One
// that it had is one of the sender's, so it is waited for even if the server says nothing of it:
// the message sync must not count it as finished (message_sync.odin).
@(private = "file")
State_roomLogSignerMayArrive :: proc(
	state: ^State,
	serverID: int,
	log: ^RoomLogRoom,
	senderUserID: int,
	signer: common.MessageSigner,
	epoch: int,
) -> bool {
	tag, _, isDevice, _ := common.MessageSigner_read(signer)
	if !isDevice ||
	   !common.RoomLogDeviceState_tagMayWriteAt(&log.state, senderUserID, tag, epoch) {
		return false
	}
	_ = State_messageSignerWaits(state, serverID, senderUserID, signer)
	return true
}

@(private = "file")
State_roomOpenEntryContent :: proc(
	state: ^State,
	serverID, roomID: int,
	keys: RoomChainKeys,
	entry: ^RoomMessageEntry,
	openedOut: ^MessageCacheOpened = nil,
) {
	encrypted := State_roomIsEncrypted(state, serverID, roomID)
	if len(entry.sealed) == 0 {
		if encrypted {
			// Only sealed messages are stored in an encrypted room; anything else is the server's.
			roomEntryHide(entry, {protection = .Hidden, failure = .NotSealed})
			return
		}
		entry.security = State_roomCheckPlain(state, serverID, roomID, keys, entry^)
		if entry.security.protection == .Hidden {
			roomEntryHide(entry, entry.security)
		} else if entry.security.protection == .Plain {
			// Protocol 27: the signature covered every reference.
			MessageFiles_deinit(&entry.files)
			entry.files = messageFilesFromPlain(entry.attachments[:])
		}
		return
	}
	decoded, decodeErr := common.decodeSealedRoomMessage(entry.sealed)
	if decodeErr != .None {
		roomEntryHide(
			entry,
			{protection = .Hidden, failure = .Sealed, sealedError = decodeErr},
		)
		return
	}
	security := RoomMessageSecurity {
		header = decoded.header,
	}
	header := decoded.header
	log := State_findRoomLog(state, serverID, roomID)
	switch {
	case log != nil && log.status == .Failed:
		security.protection = .Failed
		security.failure = .LogFailed
	case !keys.ready || log == nil || log.status != .Verified || header.epoch > log.state.version:
		security.protection = .Pending
		security.wait = .Log
	case !roomLogMembershipsInclude(log.memberships[:], entry.senderId, header.epoch):
		security.protection = .Failed
		security.failure = .NotMember
	}
	if security.protection == .Failed {
		// Failed before the signature was checked: shown only when the sender signed it.
		State_roomSettleSealed(state, serverID, roomID, keys, entry, decoded, security)
		return
	}
	if security.protection != .Plain {
		entry.security = security
		return
	}
	account, accountOK := State_senderDevices(state, serverID, roomID, entry.senderId).?
	store := State_roomChainStore(state, serverID)
	chain: ^KeyStoreRoomChain
	chainOK := false
	if store != nil {
		chain, chainOK = KeyStore_roomChain(
			store,
			roomID,
			header.epoch,
			entry.senderId,
			header.chainID,
		)
	}
	if !accountOK {
		// No identity to check the signature with: nobody is known to have sent it.
		roomEntryHide(entry, {protection = .Hidden, failure = .NoKey, header = header})
		return
	}
	signedBy := messageSignedBy(account, entry.signer)
	if signedBy.verdict == .Refused {
		roomEntryHide(entry, {protection = .Hidden, failure = .Device, header = header})
		return
	}
	// The signature needs no chain key: a message its sender did not sign is not shown, and
	// never waits for (or asks anyone for) a key.
	roomContext := common.RoomMessageContext {
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		roomID                  = roomID,
		senderUserID            = entry.senderId,
		clientMessageID         = entry.clientMessageId,
	}
	if signedBy.verdict == .Check {
		verifyErr := common.verifyRoomMessageSignature(decoded, roomContext, signedBy.key)
		if verifyErr != .None {
			roomEntryHide(
				entry,
				{
					protection = .Hidden,
					failure = .Sealed,
					sealedError = verifyErr,
					header = header,
				},
			)
			return
		}
	}
	if signedBy.device.state == .Waiting {
		if State_roomLogSignerMayArrive(
			state,
			serverID,
			log,
			entry.senderId,
			entry.signer,
			header.epoch,
		) {
			entry.security = {
				protection = .Pending,
				wait       = .Device,
				header     = header,
				device     = signedBy.device,
			}
		} else {
			roomEntryHide(
				entry,
				{protection = .Hidden, failure = .NotInLog, header = header},
			)
		}
		return
	}
	if !common.RoomLogDeviceState_mayWriteAt(
		&log.state,
		entry.senderId,
		signedBy.deviceKey,
		header.epoch,
	) {
		roomEntryHide(entry, {protection = .Hidden, failure = .NotInLog, header = header})
		return
	}
	messageDeviceSettle(&signedBy.device, entry.timestamp, entry.isLive)
	if !chainOK {
		entry.security = {protection = .Pending, wait = .Key, header = header}
		return
	}
	// #78: an unchecked key is checked by this message; one that does not open it is dropped
	// and the message waits for another copy.
	unchecked := RoomChainUncheckedKey {
		ref         = {header.epoch, entry.senderId, header.chainID},
		unchecked   = chain.unchecked,
		envelopeID  = chain.envelopeID,
		forwarderID = chain.forwarderID,
	}
	// Protocol 55 (D42): the same goes for a key that names another device than the message's. Once
	// a message has settled whose chain it is, nobody else can write on it.
	if chain.deviceKey != roomChainDevice(signedBy.deviceKey, account.accountKey) {
		if unchecked.unchecked {
			State_roomChainsDropUnchecked(
				state,
				serverID,
				roomID,
				unchecked,
				"it names another device than a message",
			)
			entry.security = {protection = .Pending, wait = .Key, header = header}
			return
		}
		roomEntryHide(
			entry,
			{
				protection = .Hidden,
				failure = .Sealed,
				sealedError = .BadSignature,
				header = header,
			},
		)
		return
	}
	messageKey, indexOK := common.deriveSenderChainMessageKey(
		chain.chainKey,
		chain.startIndex,
		header.index,
	)
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	if !indexOK && unchecked.unchecked {
		State_roomChainsDropUnchecked(state, serverID, roomID, unchecked, "it starts after a message")
		entry.security = {protection = .Pending, wait = .Key, header = header}
		return
	}
	if !indexOK {
		State_roomSettleSealed(
			state,
			serverID,
			roomID,
			keys,
			entry,
			decoded,
			{
				protection = .Failed,
				failure = .BadIndex,
				header = header,
				device = signedBy.device,
			},
		)
		return
	}
	buffer: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	plaintext, openErr := common.openRoomMessage(
		decoded,
		roomContext,
		signedBy.key,
		messageKey,
		buffer[:],
	)
	if roomMessageKeyIsWrong(decoded, openErr) && unchecked.unchecked {
		State_roomChainsDropUnchecked(state, serverID, roomID, unchecked, "it does not open a message")
		entry.security = {protection = .Pending, wait = .Key, header = header}
		return
	}
	if unchecked.unchecked && roomMessageKeyIsRight(decoded, openErr) {
		State_roomChainsKeepChecked(state, serverID, roomID, unchecked)
	}
	if openErr != .None {
		// openRoomMessage checks the signature before the body: a failure at or before it is
		// not shown, one after it (the key, the body or its padding) is.
		protection := RoomMessageProtection.Hidden
		#partial switch openErr {
		case .BadKeyCommitment, .BadCiphertext, .BadPadding:
			protection = .Failed
		}
		entry.security = {
			protection  = protection,
			failure     = .Sealed,
			sealedError = openErr,
			header      = header,
			device      = signedBy.device,
		}
		if protection == .Hidden {
			roomEntryHide(entry, entry.security)
		}
		return
	}
	opened, plainErr := common.decodeSealedDirectMessagePlaintext(plaintext)
	if plainErr == .None && opened.hasReplaces {
		// #76 M2: an edit's plaintext presented as a new message (the server replaying an
		// edit under its own client message ID) is not a message.
		wipeString(opened.content)
		common.SealedDirectMessagePlaintext_deinit(&opened)
		plainErr = .BadPlaintext
	}
	if plainErr != .None {
		entry.security = {
			protection  = .Failed,
			failure     = .Sealed,
			sealedError = plainErr,
			header      = header,
			device      = signedBy.device,
		}
		return
	}
	delete(entry.content)
	entry.content = opened.content
	opened.content = ""
	// Protocol 27: the files inside the seal, checked against what the server bound.
	MessageFiles_deinit(&entry.files)
	entry.files, entry.filesChanged = messageFilesFromSealed(
		entry.attachments[:],
		opened.attachments[:],
	)
	common.SealedDirectMessagePlaintext_deinit(&opened)
	entry.security = {protection = .Encrypted, header = header, device = signedBy.device}
	if openedOut != nil {
		openedOut^ = {
			isSet       = true,
			messageKey  = messageKey,
			identityKey = account.accountKey,
			signedBy    = signedBy.key,
		}
	}
}

// Opens a sealed room edit (#76 M2) like a new sealed message of the message's sender
// (check.senderUserID): the verified log must reach its epoch (Pending), the sender must have
// been a member of it, the seal must be signed by a device of the sender's account (check.sender:
// own, pinned or the verified log's) over the edit's client message ID before any key is
// looked for, then the chain key (Pending until it arrives), the index, the body and the
// plaintext's checks (messageEditCheckOpened). Every other failure is final.
State_roomSealedEditOpen :: proc(
	state: ^State,
	serverID: int,
	check: MessageChangeCheck,
	edit: common.MessageEdit,
	openedOut: ^MessageCacheOpened = nil,
) -> MessageEditVerdict {
	roomID := check.conversationID
	decoded, decodeErr := common.decodeSealedRoomMessage(edit.sealed)
	if decodeErr != .None {
		return {status = .Failed, failure = .Sealed, sealedError = decodeErr}
	}
	header := decoded.header
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	log := State_findRoomLog(state, serverID, roomID)
	switch {
	case log != nil && log.status == .Failed:
		return {status = .Failed, failure = .LogFailed, header = header}
	case !keys.ready || log == nil || log.status != .Verified || header.epoch > log.state.version:
		return {status = .Pending, header = header}
	case !roomLogMembershipsInclude(log.memberships[:], check.senderUserID, header.epoch):
		return {status = .Failed, failure = .NotMember, header = header}
	}
	account, hasAccount := check.sender.?
	if !hasAccount {
		if check.identityMayArrive {
			return {status = .Pending, header = header}
		}
		return {status = .Failed, failure = .NoKey, header = header}
	}
	signedBy := messageSignedBy(account, edit.signer)
	if signedBy.verdict == .Refused {
		return {status = .Failed, failure = .Device, header = header}
	}
	roomContext := common.RoomMessageContext {
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		roomID                  = roomID,
		senderUserID            = check.senderUserID,
		clientMessageID         = edit.clientMessageId,
	}
	if signedBy.verdict == .Check {
		verifyErr := common.verifyRoomMessageSignature(decoded, roomContext, signedBy.key)
		if verifyErr != .None {
			return {
				status = .Failed,
				failure = .Signature,
				sealedError = verifyErr,
				header = header,
			}
		}
	}
	if signedBy.device.state == .Waiting {
		if State_roomLogSignerMayArrive(
			state,
			serverID,
			log,
			check.senderUserID,
			edit.signer,
			header.epoch,
		) {
			return {status = .Pending, device = signedBy.device, header = header}
		}
		return {status = .Failed, failure = .NotInLog, header = header}
	}
	if !common.RoomLogDeviceState_mayWriteAt(
		&log.state,
		check.senderUserID,
		signedBy.deviceKey,
		header.epoch,
	) {
		return {status = .Failed, failure = .NotInLog, header = header}
	}
	store := State_roomChainStore(state, serverID)
	if store == nil {
		return {status = .Pending, header = header}
	}
	chain, chainOK := KeyStore_roomChain(
		store,
		roomID,
		header.epoch,
		check.senderUserID,
		header.chainID,
	)
	if !chainOK {
		return {status = .Pending, header = header}
	}
	// #78: an edit checks an unchecked key like a message does, and whose chain it is.
	unchecked := RoomChainUncheckedKey {
		ref         = {header.epoch, check.senderUserID, header.chainID},
		unchecked   = chain.unchecked,
		envelopeID  = chain.envelopeID,
		forwarderID = chain.forwarderID,
	}
	if chain.deviceKey != roomChainDevice(signedBy.deviceKey, account.accountKey) {
		if unchecked.unchecked {
			State_roomChainsDropUnchecked(
				state,
				serverID,
				roomID,
				unchecked,
				"it names another device than an edit",
			)
			return {status = .Pending, header = header}
		}
		return {
			status = .Failed,
			failure = .Signature,
			sealedError = .BadSignature,
			header = header,
		}
	}
	messageKey, indexOK := common.deriveSenderChainMessageKey(
		chain.chainKey,
		chain.startIndex,
		header.index,
	)
	defer crypto.zero_explicit(&messageKey, size_of(messageKey))
	if !indexOK && unchecked.unchecked {
		State_roomChainsDropUnchecked(state, serverID, roomID, unchecked, "it starts after an edit")
		return {status = .Pending, header = header}
	}
	if !indexOK {
		return {status = .Failed, failure = .BadIndex, header = header}
	}
	buffer: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	plaintext, openErr := common.openRoomMessage(
		decoded,
		roomContext,
		signedBy.key,
		messageKey,
		buffer[:],
	)
	if roomMessageKeyIsWrong(decoded, openErr) && unchecked.unchecked {
		State_roomChainsDropUnchecked(state, serverID, roomID, unchecked, "it does not open an edit")
		return {status = .Pending, header = header}
	}
	if unchecked.unchecked && roomMessageKeyIsRight(decoded, openErr) {
		State_roomChainsKeepChecked(state, serverID, roomID, unchecked)
	}
	if openErr != .None {
		return {status = .Failed, failure = .Sealed, sealedError = openErr, header = header}
	}
	opened, plainErr := common.decodeSealedDirectMessagePlaintext(plaintext)
	defer {
		wipeString(opened.content)
		common.SealedDirectMessagePlaintext_deinit(&opened)
	}
	if plainErr != .None {
		return {status = .Failed, failure = .Sealed, sealedError = plainErr, header = header}
	}
	verdict := messageEditCheckOpened(check, edit, &opened)
	verdict.header = header
	verdict.device = signedBy.device
	if openedOut != nil {
		openedOut^ = {
			isSet       = true,
			messageKey  = messageKey,
			identityKey = account.accountKey,
			signedBy    = signedBy.key,
		}
	}
	return verdict
}

// The message key of one sealed message or edit of roomID, to hand over with a report (#267): it
// opens that one position of the sender's chain, and neither the chain key nor any other
// position follows from it. Only from a chain a message has proven (#78); false without one.
State_roomMessageKey :: proc(
	state: ^State,
	serverID, roomID, senderID: int,
	sealed: []u8,
) -> (
	key: common.MessageKey,
	ok: bool,
) {
	decoded, decodeErr := common.decodeSealedRoomMessage(sealed)
	store := State_roomChainStore(state, serverID)
	if decodeErr != .None || store == nil {
		return {}, false
	}
	header := decoded.header
	chain, held := KeyStore_roomChain(store, roomID, header.epoch, senderID, header.chainID)
	if !held || chain.unchecked {
		return {}, false
	}
	return common.deriveSenderChainMessageKey(chain.chainKey, chain.startIndex, header.index)
}

// Marks the later of two opened messages from one sender with the same client message ID or
// the same chain index a replay (the server refuses both; this catches one that did not).
//
// Protocol 22: a verified plaintext message with the same sender and client message ID as an
// earlier one is a replay too (a server repeating a signed message).
RoomCache_checkReplay :: proc(cache: ^RoomCache, index: int) {
	entry := &cache.messages[index]
	if entry.security.protection != .Encrypted && entry.security.protection != .Plain {
		return
	}
	for &other, otherIndex in cache.messages {
		if otherIndex == index ||
		   other.security.protection != entry.security.protection ||
		   other.senderId != entry.senderId {
			continue
		}
		sameID := other.clientMessageId == entry.clientMessageId
		samePosition :=
			entry.security.protection == .Encrypted &&
			other.security.header.chainID == entry.security.header.chainID &&
			other.security.header.epoch == entry.security.header.epoch &&
			other.security.header.index == entry.security.header.index
		if !sameID && !samePosition {
			continue
		}
		later := entry
		if other.id > entry.id {
			later = &other
		}
		wipeString(later.content)
		delete(later.content)
		later.content = ""
		later.security.protection = .Failed
		later.security.failure = .Replayed
		return
	}
}

@(private = "file")
State_roomCache :: proc(state: ^State, serverID, roomID: int) -> ^RoomCache {
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return nil
	}
	cache := &state.server_room_caches[cacheIndex]
	roomIndex := ServerRoomCache_roomCacheIndex(cache^, roomID)
	if roomIndex < 0 {
		return nil
	}
	return &cache.roomCaches[roomIndex]
}

// Opens the cached message messageID of roomID (just merged) and follows up on it.
State_roomChainsOpenMessage :: proc(state: ^State, serverID, roomID, messageID: int) {
	cache := State_roomCache(state, serverID, roomID)
	if cache == nil {
		return
	}
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	for index in 0 ..< len(cache.messages) {
		if cache.messages[index].id == messageID {
			State_roomOpenEntry(state, serverID, roomID, keys, &cache.messages[index])
			RoomCache_checkReplay(cache, index)
			break
		}
	}
	State_roomChainsFollowUp(state, serverID, roomID)
}

// Opens every cached message of roomID that has not been looked at (a history page just merged
// them as Pending with no reason).
State_roomChainsOpenNew :: proc(state: ^State, serverID, roomID: int) {
	cache := State_roomCache(state, serverID, roomID)
	if cache == nil {
		return
	}
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	encrypted := State_roomIsEncrypted(state, serverID, roomID)
	for index in 0 ..< len(cache.messages) {
		entry := &cache.messages[index]
		unopened := entry.security.protection == .Pending && entry.security.wait == .None
		if unopened || (encrypted && entry.security.protection == .Plain) {
			State_roomOpenEntry(state, serverID, roomID, keys, entry)
			RoomCache_checkReplay(cache, index)
		}
	}
	State_roomChainsFollowUp(state, serverID, roomID)
}

// Keys, the log or the message cache's file arrived for roomID: what waits is opened again at the
// end of the frame, once for all that came in it. Until then nothing is asked for
// (State_roomChainsFollowUp), because it may just have come.
State_roomChainsReopenLater :: proc(state: ^State, serverID, roomID: int) {
	State_messageSyncRecheck(state, serverID, .Room, roomID)
	State_roomChainRoom(state, serverID, roomID).reopenDue = true
}

// Opens again what waited in roomID (keys or the log arrived). Failures are never reopened.
State_roomChainsReopenPending :: proc(state: ^State, serverID, roomID: int) {
	State_messageSyncRecheck(state, serverID, .Room, roomID)
	if room := State_findRoomChains(state, serverID, roomID); room != nil {
		room.reopenDue = false
	}
	cache := State_roomCache(state, serverID, roomID)
	if cache == nil {
		State_roomChainsFollowUp(state, serverID, roomID)
		return
	}
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	for index in 0 ..< len(cache.messages) {
		entry := &cache.messages[index]
		if entry.security.protection != .Pending && !roomEntryMayOpenNow(entry^) {
			// #76 M2: an opened message's sealed edits that waited for a chain or the log.
			if !entry.deleted && messageEditViewHasPending(entry.edit) {
				State_roomEntrySettleEdits(state, serverID, roomID, entry)
			}
			continue
		}
		State_roomOpenEntry(state, serverID, roomID, keys, entry)
		RoomCache_checkReplay(cache, index)
		if entry.security.protection != .Pending {
			State_roomChainNote(
				state,
				{kind = .Opened, serverID = serverID, roomID = roomID, messageID = entry.id},
			)
		}
	}
	// What still waits: the log, the room's envelopes, or the senders.
	State_roomChainsFollowUp(state, serverID, roomID)
}

// Whether a message that is settled as Hidden may say more after lists arrived: a sealed one by a
// device that nobody had heard of. A plaintext one was wiped and comes with the next page.
@(private = "file")
roomEntryMayOpenNow :: proc(entry: RoomMessageEntry) -> bool {
	return(
		entry.security.protection == .Hidden &&
		entry.security.failure == .Device &&
		len(entry.sealed) > 0 \
	)
}

// The follow-up after a sealed edit was checked (#76 M2): what State_roomChainsFollowUp does
// for messages, for the edits that wait.
State_roomChainsEditsFollowUp :: proc(state: ^State, serverID, roomID: int) {
	if State_roomIsEncrypted(state, serverID, roomID) {
		State_roomChainsFollowUp(state, serverID, roomID)
	}
}

// What one opened message's pending sealed edits wait for (#76 M2): the log when it is behind
// an edit's epoch, the sender's pin, else the edit's chain (appended to chains).
@(private = "file")
State_roomChainsEditWaits :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: RoomMessageEntry,
	waitsForLog, waitsForSender: ^bool,
	chains: ^[dynamic]RoomChainRef,
) {
	if entry.deleted || !messageEditViewHasPending(entry.edit) {
		return
	}
	log := State_findRoomLog(state, serverID, roomID)
	store := State_roomChainStore(state, serverID)
	consider := proc(
		edit: common.MessageEdit,
		entry: RoomMessageEntry,
		roomID: int,
		log: ^RoomLogRoom,
		store: ^KeyStore,
		waitsForLog, waitsForSender: ^bool,
		chains: ^[dynamic]RoomChainRef,
	) {
		decoded, err := common.decodeSealedRoomMessage(edit.sealed)
		if err != .None {
			return
		}
		header := decoded.header
		if log == nil || log.status != .Verified || header.epoch > log.state.version {
			waitsForLog^ = true
			return
		}
		if store == nil {
			return
		}
		_, held := KeyStore_roomChain(
			store,
			roomID,
			header.epoch,
			entry.senderId,
			header.chainID,
		)
		if held {
			// Held: what it waits for is the sender's pin.
			waitsForSender^ = true
			return
		}
		ref := RoomChainRef{header.epoch, entry.senderId, header.chainID}
		if !slice.contains(chains[:], ref) {
			append(chains, ref)
		}
	}
	if entry.edit.status == .Pending && len(entry.lastEdit.sealed) > 0 {
		consider(entry.lastEdit, entry, roomID, log, store, waitsForLog, waitsForSender, chains)
	}
	for edit, index in entry.edit.edits {
		status := entry.edit.editStatuses[index]
		if (status == .Pending || status == .None) && len(edit.sealed) > 0 {
			consider(edit, entry, roomID, log, store, waitsForLog, waitsForSender, chains)
		}
	}
}

// After messages were opened: fetch the log when it is behind them, the room's envelopes once
// per session when a chain is missing, and then ask the senders of the chains still missing.
// #76 M2: sealed edits that wait count too, and #85 what the message sync waits for, also in rooms
// whose messages are not loaded.
@(private = "file")
State_roomChainsFollowUp :: proc(state: ^State, serverID, roomID: int) {
	if room := State_findRoomChains(state, serverID, roomID); room != nil && room.reopenDue {
		return
	}
	cache := State_roomCache(state, serverID, roomID)
	messages := cache != nil ? cache.messages[:] : nil
	waitsForLog, waitsForKey := false, false
	senders := make([dynamic]int, 0, 4, context.temp_allocator)
	editChains := make([dynamic]RoomChainRef, 0, 4, context.temp_allocator)
	State_messageSyncRoomWaits(state, serverID, roomID, &waitsForLog, &editChains)
	for entry in messages {
		editWaitsForSender := false
		State_roomChainsEditWaits(
			state,
			serverID,
			roomID,
			entry,
			&waitsForLog,
			&editWaitsForSender,
			&editChains,
		)
		if editWaitsForSender && !slice.contains(senders[:], entry.senderId) {
			append(&senders, entry.senderId)
		}
		if entry.security.protection != .Pending {
			continue
		}
		waitsForLog = waitsForLog || entry.security.wait == .Log
		waitsForKey = waitsForKey || entry.security.wait == .Key
		if entry.security.wait == .Sender && !slice.contains(senders[:], entry.senderId) {
			append(&senders, entry.senderId)
		}
	}
	waitsOnScreen := waitsForKey
	waitsForKey = waitsForKey || len(editChains) > 0
	// Plaintext messages whose senders' identity keys are not pinned yet (protocol 22).
	if len(senders) > 0 {
		State_e2eeRequestUserKeys(state, serverID, senders[:])
	}
	if waitsForLog {
		State_requestRoomLog(state, serverID, roomID)
	}
	if !waitsForKey {
		return
	}
	room := State_roomChainRoom(state, serverID, roomID)
	if room.keysFetching {
		return
	}
	if !waitsOnScreen && State_roomChainsHoldsAll(state, serverID, roomID, editChains[:]) {
		// They are here (#79), and the message sync has not looked at its items again yet: it does
		// so a few at a time.
		return
	}
	if State_roomChainsHistoryComes(state, serverID, room, State_roomChainsNowMS(state)) {
		room.historyFollowUp = true
		return
	}
	if !room.keysFetched {
		State_roomChainsFetchKeys(state, serverID, roomID, room.fetchResumeID)
		return
	}
	for ref in editChains {
		State_roomChainsRequestKey(state, serverID, roomID, ref)
	}
	cache = State_roomCache(state, serverID, roomID)
	messages = cache != nil ? cache.messages[:] : nil
	for entry in messages {
		if entry.security.protection != .Pending || entry.security.wait != .Key {
			continue
		}
		State_roomChainsRequestKey(
			state,
			serverID,
			roomID,
			RoomChainRef {
				epoch = entry.security.header.epoch,
				senderUserID = entry.senderId,
				chainID = entry.security.header.chainID,
			},
		)
	}
}

// Whether this profile holds every chain of refs, checked or not.
@(private = "file")
State_roomChainsHoldsAll :: proc(
	state: ^State,
	serverID, roomID: int,
	refs: []RoomChainRef,
) -> bool {
	store := State_roomChainStore(state, serverID)
	if store == nil {
		return false
	}
	for ref in refs {
		if _, held := KeyStore_roomChain(
			store,
			roomID,
			ref.epoch,
			ref.senderUserID,
			ref.chainID,
		); !held {
			return false
		}
	}
	return true
}

// Whether what waits for a key in room has to wait for live envelopes of older chains to end (#79).
// Asked only when something waits, because the first time starts the clock of
// ROOM_CHAIN_HISTORY_WAIT_MAX_MS.
@(private = "file")
State_roomChainsHistoryComes :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomChainRoom,
	nowMS: i64,
) -> bool {
	joinedEpoch := 0
	if log := State_findRoomLog(state, serverID, room.roomID);
	   log != nil && log.status == .Verified {
		selfUserID := State_selfUserID(state, serverID)
		for membership in log.memberships {
			if membership.userID == selfUserID && membership.untilEpoch == 0 {
				joinedEpoch = membership.fromEpoch
			}
		}
	}
	if room.historyWaitMS == 0 || joinedEpoch > room.historyJoinedEpoch {
		room.historyWaitMS = nowMS
		room.historyJoinedEpoch = joinedEpoch
	}
	waited, quiet := nowMS - room.historyWaitMS, nowMS - room.historyLiveMS
	// Below 0 the computer's clock was set back.
	return(
		waited >= 0 &&
		waited < ROOM_CHAIN_HISTORY_WAIT_MAX_MS &&
		quiet >= 0 &&
		quiet < ROOM_CHAIN_HISTORY_QUIET_MS \
	)
}

// A live envelope brought a chain of epoch that this profile did not have: whether it is from
// before this account was a member.
@(private = "file")
State_roomChainsNoteHistory :: proc(state: ^State, serverID, roomID, epoch: int) {
	log := State_findRoomLog(state, serverID, roomID)
	if log == nil ||
	   roomLogMembershipsInclude(
		   log.memberships[:],
		   State_selfUserID(state, serverID),
		   epoch,
	   ) {
		return
	}
	room := State_roomChainRoom(state, serverID, roomID)
	room.historyLiveMS = State_roomChainsNowMS(state)
}

// Fetches roomID's envelopes again from the start (the harness's `room-keys ROOM_ID fetch`).
// "" when the request went out, else why not (temp).
State_roomChainsFetchKeysNow :: proc(state: ^State, serverID, roomID: int) -> string {
	room := State_roomChainRoom(state, serverID, roomID)
	room.keysFetched = false
	room.fetchResumeID = 0
	request := RoomChainRequest {
		kind   = .FetchKeys,
		roomID = roomID,
	}
	errorMessage := State_sendRoomChainRequest(state, serverID, request)
	room = State_roomChainRoom(state, serverID, roomID)
	room.keysFetching = len(errorMessage) == 0
	return errorMessage
}

@(private = "file")
State_roomChainsFetchKeys :: proc(state: ^State, serverID, roomID, afterID: int) {
	room := State_roomChainRoom(state, serverID, roomID)
	errorMessage := State_sendRoomChainRequest(
		state,
		serverID,
		{kind = .FetchKeys, roomID = roomID, afterID = afterID},
	)
	room = State_roomChainRoom(state, serverID, roomID)
	room.keysFetching = len(errorMessage) == 0
}

// Asks ref's sender to re-seal its chain, once per session. This account's own only when it has
// another device that may have it.
@(private = "file")
State_roomChainsRequestKey :: proc(state: ^State, serverID, roomID: int, ref: RoomChainRef) {
	if ref.senderUserID == State_selfUserID(state, serverID) &&
	   !State_ownHasOtherDevices(state, serverID) {
		return
	}
	if State_roomKeyNeverComes(state, serverID, roomID, ref.senderUserID, ref.epoch) {
		return
	}
	room := State_roomChainRoom(state, serverID, roomID)
	for requested in room.requested {
		if requested == ref {
			return
		}
	}
	refs := [1]RoomChainRef{ref}
	if State_roomChainsHoldsAll(state, serverID, roomID, refs[:]) {
		// A second copy would not be taken. A held one that is wrong is dropped by the message that
		// shows it, and asked for then.
		return
	}
	errorMessage := State_sendRoomChainRequest(
		state,
		serverID,
		{
			kind = .RequestKey,
			roomID = roomID,
			epoch = ref.epoch,
			senderUserID = ref.senderUserID,
			chainID = ref.chainID,
		},
	)
	if len(errorMessage) == 0 {
		room = State_roomChainRoom(state, serverID, roomID)
		append(&room.requested, ref)
	}
}

// ── Checking keys (protocol 34, #78) ─────────────────────────────

// An unchecked chain a message is about to check: the chain and the envelope it came from.
RoomChainUncheckedKey :: struct {
	ref:         RoomChainRef,
	unchecked:   bool,
	envelopeID:  int,
	forwarderID: int,
}

// Whether err, from opening message after its signature verified, says that the key is not the
// message's. Since version 2 (protocol 49) a message commits to its key, so a body that does not
// open after that is the sender's doing; version 1 cannot tell the two apart.
roomMessageKeyIsWrong :: proc(message: common.SealedRoomMessage, err: common.E2EEError) -> bool {
	return(
		err == .BadKeyCommitment ||
		(err == .BadCiphertext && message.version == common.SEALED_ROOM_MESSAGE_V1_VERSION) \
	)
}

// Whether err, from opening message after its signature verified, says that the key is the
// message's: the commitment held (version 2), or the body's AEAD did (version 1).
roomMessageKeyIsRight :: proc(message: common.SealedRoomMessage, err: common.E2EEError) -> bool {
	#partial switch err {
	case .None, .BadPadding:
		return true
	case .BadCiphertext:
		return !roomMessageKeyIsWrong(message, err)
	}
	return false
}

@(private = "file")
State_roomChainsNowMS :: proc(state: ^State) -> i64 {
	if state.roomChainNowOverrideMS != 0 {
		return state.roomChainNowOverrideMS
	}
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
RoomChainRoom_retry :: proc(room: ^RoomChainRoom, ref: RoomChainRef) -> ^RoomChainRetry {
	for &retry in room.retries {
		if retry.ref == ref {
			return &retry
		}
	}
	append(&room.retries, RoomChainRetry{ref = ref})
	return &room.retries[len(room.retries) - 1]
}

// Rejects envelope envelopeID of ref's chain (forwarderID's; 0 for a SenderKey envelope)
// because of why: it is never opened again, the server is asked to drop this account's copy
// (at most ROOM_CHAIN_REJECTS_MAX per chain and session), and while retries remain the room's
// envelopes are fetched and the chain asked for again once the next back-off step has passed
// (State_roomChainsTick). Logged with no key material and reported to nobody.
@(private = "file")
State_roomChainsReject :: proc(
	state: ^State,
	serverID, roomID: int,
	ref: RoomChainRef,
	envelopeID, forwarderID: int,
	why: string,
) {
	room := State_roomChainRoom(state, serverID, roomID)
	if envelopeID > 0 && !slice.contains(room.rejectedEnvelopes[:], envelopeID) {
		append(&room.rejectedEnvelopes, envelopeID)
	}
	retry := RoomChainRoom_retry(room, ref)
	sendReject := envelopeID > 0 && retry.rejects < ROOM_CHAIN_REJECTS_MAX
	if sendReject {
		retry.rejects += 1
	}
	if retry.dueMS == 0 && retry.retries < ROOM_CHAIN_RETRIES_MAX {
		retry.dueMS = State_roomChainsNowMS(state) + ROOM_CHAIN_RETRY_DELAYS_MS[retry.retries]
		retry.retries += 1
	}
	fmt.eprintfln(
		"[E2EE] Rejected key envelope %d of room %d (epoch %d, sender %d, forwarder %d): %s",
		envelopeID,
		roomID,
		ref.epoch,
		ref.senderUserID,
		forwarderID,
		why,
	)
	if sendReject {
		State_sendRoomChainRequest(
			state,
			serverID,
			{kind = .RejectEnvelope, roomID = roomID, envelopeID = envelopeID},
		)
	}
}

// key's chain did not open the message or edit that checked it: it is dropped and its envelope
// rejected.
@(private = "file")
State_roomChainsDropUnchecked :: proc(
	state: ^State,
	serverID, roomID: int,
	key: RoomChainUncheckedKey,
	why: string,
) {
	if store := State_roomChainStore(state, serverID); store != nil {
		KeyStore_removeRoomChain(
			store,
			roomID,
			key.ref.epoch,
			key.ref.senderUserID,
			key.ref.chainID,
		)
	}
	State_roomChainsReject(state, serverID, roomID, key.ref, key.envelopeID, key.forwarderID, why)
	State_roomChainNote(
		state,
		{
			kind = .Key,
			serverID = serverID,
			roomID = roomID,
			ref = key.ref,
			outcome = .Rejected,
			forwarderID = key.forwarderID,
		},
	)
}

// key's chain opened a message or edit: it is kept like any checked chain, and saved.
@(private = "file")
State_roomChainsKeepChecked :: proc(
	state: ^State,
	serverID, roomID: int,
	key: RoomChainUncheckedKey,
) {
	store := State_roomChainStore(state, serverID)
	if store == nil {
		return
	}
	chain, found := KeyStore_roomChain(
		store,
		roomID,
		key.ref.epoch,
		key.ref.senderUserID,
		key.ref.chainID,
	)
	if !found || !chain.unchecked {
		return
	}
	chain.unchecked = false
	chain.envelopeID = 0
	chain.forwarderID = 0
	State_e2eeSaveLater(state, serverID)
	State_roomChainNote(
		state,
		{
			kind = .Key,
			serverID = serverID,
			roomID = roomID,
			ref = key.ref,
			outcome = .Stored,
			forwarderID = key.forwarderID,
		},
	)
}

// Retries whose back-off has passed (#78): the room's envelopes are fetched again and the chain
// asked for again (State_roomChainsFollowUp). The frame loop and the harness call it.
State_roomChainsTick :: proc(state: ^State) {
	State_roomChainsRetrySetup(state)
	now := State_roomChainsNowMS(state)
	due := make([dynamic][2]int, context.temp_allocator)
	for &chains in state.roomChains {
		for &room in chains.rooms {
			found := false
			for &retry in room.retries {
				if retry.dueMS == 0 || now < retry.dueMS {
					continue
				}
				retry.dueMS = 0
				if store := State_roomChainStore(state, chains.serverID); store != nil {
					held, isHeld := KeyStore_roomChain(
						store,
						room.roomID,
						retry.ref.epoch,
						retry.ref.senderUserID,
						retry.ref.chainID,
					)
					if isHeld && !held.unchecked {
						// A good copy arrived meanwhile.
						continue
					}
				}
				found = true
				for index := len(room.requested) - 1; index >= 0; index -= 1 {
					if room.requested[index] == retry.ref {
						ordered_remove(&room.requested, index)
					}
				}
			}
			if found {
				// An envelope on a page that was here already.
				room.keysFetched = false
				room.fetchResumeID = 0
			}
			if room.historyFollowUp &&
			   !State_roomChainsHistoryComes(state, chains.serverID, &room, now) {
				room.historyFollowUp = false
				found = true
			}
			if found {
				append(&due, [2]int{chains.serverID, room.roomID})
			}
		}
	}
	for item in due {
		State_roomChainsFollowUp(state, item[0], item[1])
	}
	State_roomChainsFinishFrame(state)
}

// Looks again at the waiting messages of the rooms that got something in this frame (#79, the top
// of this file). Returns whether there were any.
State_roomChainsReopenDue :: proc(state: ^State) -> (reopened: bool) {
	// By index: opening a message can add a room.
	for serverIndex := 0; serverIndex < len(state.roomChains); serverIndex += 1 {
		for index := 0; index < len(state.roomChains[serverIndex].rooms); index += 1 {
			room := &state.roomChains[serverIndex].rooms[index]
			if room.reopenDue {
				serverID := state.roomChains[serverIndex].serverID
				State_roomChainsReopenPending(state, serverID, room.roomID)
				reopened = true
			}
		}
	}
	return reopened
}

// The end of a frame (#79): the next forwards go out, and the key stores that changed are written.
State_roomChainsFinishFrame :: proc(state: ^State) {
	budget := ROOM_CHAIN_FORWARDS_PER_FRAME
	for serverIndex := 0; serverIndex < len(state.roomChains); serverIndex += 1 {
		for index := 0; index < len(state.roomChains[serverIndex].rooms); index += 1 {
			serverID := state.roomChains[serverIndex].serverID
			roomID := state.roomChains[serverIndex].rooms[index].roomID
			State_roomChainsForwardSome(state, serverID, roomID, &budget)
		}
	}
	State_e2eeSaveDueStores(state)
}

// When the window has to come back although no event wakes it: at once (0) for what this frame
// noted after its turn, soon for the next forwards, or -1. Newcomers whose keys are missing do not
// count: their coming is an event.
State_roomChainsNextWaitMS :: proc(state: ^State) -> int {
	for e2ee in state.e2ee {
		if e2ee.saveDue {
			return 0
		}
	}
	wait := -1
	for &chains in state.roomChains {
		for &room in chains.rooms {
			if room.reopenDue {
				return 0
			}
			if room.historyFollowUp {
				wait = wait < 0 ? ROOM_CHAIN_HISTORY_QUIET_MS : wait
			}
			if wait == ROOM_CHAIN_FORWARDS_WAIT_MS ||
			   !State_roomChainsMayForward(state, chains.serverID, &room) {
				continue
			}
			for forwards in room.forwards {
				_, waits := State_roomRequesterKeys(
					state,
					chains.serverID,
					forwards.newcomerUserID,
				)
				if !waits {
					wait = ROOM_CHAIN_FORWARDS_WAIT_MS
				}
			}
		}
	}
	return wait
}

// #285: requests of a room that the server refused go out again once their pause passed. A
// distribution nobody acknowledged is sealed again for the same chain: no message was sent on
// it yet (they wait in the queue), and the server stores a second envelope of a chain if it did
// store the first.
@(private = "file")
State_roomChainsRetrySetup :: proc(state: ^State) {
	nowMS := State_e2eeNowMS(state)
	due := make([dynamic][2]int, context.temp_allocator)
	for &chains in state.roomChains {
		if !State_isServerConnected(state, chains.serverID) {
			continue
		}
		for &room in chains.rooms {
			ownKeyDue := room.ownKeyDueMS != 0 && nowMS >= room.ownKeyDueMS
			setupDue := room.setupRetry.dueMS != 0 && !E2EERetry_paused(room.setupRetry, nowMS)
			if ownKeyDue {
				// State_e2eeTick sent the bundle again.
				room.ownKeyDueMS = 0
			}
			if setupDue {
				room.setupRetry.dueMS = 0
				if room.distribution == .Sent {
					room.distribution = .None
				}
			}
			if ownKeyDue || setupDue {
				append(&due, [2]int{chains.serverID, room.roomID})
			}
		}
	}
	for item in due {
		State_roomChainsFollowUp(state, item[0], item[1])
		State_roomChainsPump(state, item[0], item[1])
		if room := State_findRoomChains(state, item[0], item[1]);
		   room != nil && len(room.queued) == 0 && !room.keysFetching {
			room.setupRetry = {}
		}
	}
}

// What a room's composer says while messages wait for encryption and a few tries failed (#285),
// or "".
State_roomKeyRetryText :: proc(state: ^State, serverID, roomID: int) -> string {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || len(room.queued) == 0 {
		return ""
	}
	if note := State_roomLogRemovalNote(state, serverID, roomID); len(note) > 0 {
		return note
	}
	failures := room.setupRetry.failures
	if log := State_findRoomLog(state, serverID, roomID); log != nil {
		failures = max(failures, log.fetchRetry.failures)
	}
	if index := State_e2eeServerIndex(state^, serverID);
	   index >= 0 && room.hasSending && room.distribution == .None {
		failures = max(failures, state.e2ee[index].keyRetry.failures)
	}
	if failures >= E2EE_RETRY_NOTE_AFTER || room.ownKeyDueMS != 0 {
		return ROOM_KEY_RETRY_TEXT
	}
	return ""
}

// ── Receiving distributions ──────────────────────────────────────

// Handles one envelope: opens and keeps its chain, or says why not. Takes ownership of
// envelope when it waits for the log or for the device that signed it (Pending). Protocol 34 (#78):
// a chain someone else sent is kept unchecked until a message of it opens (Unchecked); an envelope
// for this account that does not open, or that it may not take, is rejected; a rejected one is
// never opened again.
@(private = "file")
State_roomChainsTakeEnvelope :: proc(
	state: ^State,
	serverID: int,
	keys: RoomChainKeys,
	envelope: ^common.RoomKeyEnvelope,
) -> (
	outcome: RoomChainKeyOutcome,
	openErr: common.E2EEError,
) {
	roomID := envelope.roomId
	log := State_findRoomLog(state, serverID, roomID)
	if log != nil && log.status == .Failed {
		return .Failed, .None
	}
	if !keys.ready ||
	   log == nil ||
	   log.status != .Verified ||
	   envelope.epoch > log.state.version {
		State_roomChainsHoldEnvelope(state, serverID, envelope)
		State_requestRoomLog(state, serverID, roomID)
		return .Pending, .None
	}
	store := State_roomChainStore(state, serverID)
	if store == nil {
		return .Failed, .None
	}
	if _, found := KeyStore_roomChain(
		store,
		roomID,
		envelope.epoch,
		envelope.senderId,
		envelope.chainId,
	); found {
		return .Duplicate, .None
	}
	ref := RoomChainRef{envelope.epoch, envelope.senderId, envelope.chainId}
	if room := State_findRoomChains(state, serverID, roomID);
	   room != nil && envelope.id > 0 && slice.contains(room.rejectedEnvelopes[:], envelope.id) {
		return .Duplicate, .None
	}
	reject :: proc(
		state: ^State,
		serverID: int,
		envelope: ^common.RoomKeyEnvelope,
		why: string,
	) {
		State_roomChainsReject(
			state,
			serverID,
			envelope.roomId,
			{envelope.epoch, envelope.senderId, envelope.chainId},
			envelope.id,
			envelope.forwarderId,
			why,
		)
	}
	forward := envelope.forwarderId != 0
	if forward &&
	   (log.state.historyVisibility != .Full ||
			   envelope.forwarderId <= 0 ||
			   envelope.forwarderId == envelope.senderId ||
			   !roomLogMembershipsOverlap(
				   log.memberships[:],
				   envelope.forwarderId,
				   keys.ownUserID,
			   )) {
		// From join rooms never take forwards; in Full history rooms only from someone who was
		// a member while this account was. Its copy would block one this account may take.
		reject(state, serverID, envelope, "a forward this account may not take")
		return .NotAllowed, .None
	}
	if !roomLogMembershipsInclude(log.memberships[:], envelope.senderId, envelope.epoch) {
		return .NotMember, .None
	}
	// Protocol 55: whose chain it is. An envelope from before names nothing and belongs to the
	// account key, and there is none for an epoch whose log knows devices.
	isUnnamed := envelope.logHash == {}
	if isUnnamed && log.deviceVersion != 0 && envelope.epoch >= log.deviceVersion {
		reject(state, serverID, envelope, "it does not name the member list's entry")
		return .Failed, .None
	}
	// Signed by a device of the chain's sender, or (a forward) of the forwarder.
	signerID := forward ? envelope.forwarderId : envelope.senderId
	sender, senderOK := State_senderDevices(state, serverID, roomID, envelope.senderId).?
	signer, signerOK := State_senderDevices(state, serverID, roomID, signerID).?
	if !senderOK || !signerOK {
		return .NotMember, .None
	}
	chainDevice := isUnnamed ? common.DevicePublicKeyBytes(sender.accountKey) : envelope.deviceKey
	if !common.RoomLogDeviceState_mayWriteAt(
		&log.state,
		envelope.senderId,
		chainDevice,
		envelope.epoch,
	) {
		return .NotMember, .None
	}
	signedBy := messageSignedBy(signer, envelope.signer)
	switch signedBy.verdict {
	case .Refused:
		reject(state, serverID, envelope, "its signer may not sign")
		return .Failed, .BadSignature
	case .Unknown:
		if State_messageSignerWaits(state, serverID, signerID, envelope.signer) {
			State_roomChainsHoldEnvelope(state, serverID, envelope)
			return .Pending, .None
		}
		return .Failed, .BadSignature
	case .Check:
	}
	if !keys.hasOwnKeyPair {
		return .Failed, .NoWrapForRecipient
	}
	binding := common.RoomKeyBinding{envelope.logHash, chainDevice}
	distribution: common.SenderKeyDistribution
	err: common.E2EEError
	if forward {
		distribution, err = common.openRoomKeyForward(
			envelope.envelope,
			common.RoomKeyForwardAADFields {
				serverIdentityPublicKey = keys.serverIdentityPublicKey,
				roomID = roomID,
				epoch = envelope.epoch,
				senderUserID = envelope.senderId,
				chainID = envelope.chainId,
				forwarderUserID = envelope.forwarderId,
				recipientUserID = keys.ownUserID,
				binding = binding,
			},
			signedBy.key,
			keys.ownKeyPair,
			common.RoomKeyEnvelope_ownWrap(envelope^),
			keys.ownKEMKey,
			keys.olderKeys,
		)
	} else {
		distribution, err = common.openSenderKeyDistribution(
			envelope.envelope,
			common.RoomKeyAADFields {
				serverIdentityPublicKey = keys.serverIdentityPublicKey,
				roomID = roomID,
				epoch = envelope.epoch,
				senderUserID = envelope.senderId,
				chainID = envelope.chainId,
				binding = binding,
			},
			signedBy.key,
			keys.ownUserID,
			keys.ownKeyPair,
			common.RoomKeyEnvelope_ownWrap(envelope^),
			keys.ownKEMKey,
			keys.olderKeys,
		)
	}
	defer crypto.zero_explicit(&distribution, size_of(distribution))
	#partial switch err {
	case .None, .NoWrapForRecipient, .UnknownWrapKey:
		// The signature was good, whether there is a wrap or not.
		isSettled := false
		outcome, isSettled = State_roomChainsCheckLogHash(
			state,
			serverID,
			envelope,
			signerID,
			signedBy.device.state,
		)
		if isSettled {
			return outcome, .None
		}
	}
	if err == .NoWrapForRecipient {
		return .NotForMe, .None
	}
	if err == .UnknownWrapKey {
		return .UnknownKey, .None
	}
	if err != .None {
		// Addressed to this account and it does not open (a wrap for an older encryption key,
		// a bad seal): its copy would block a good one.
		reject(state, serverID, envelope, "it does not open")
		return .Failed, err
	}
	// This device's own chain needs no check when it signed the envelope itself; any other, and a
	// forward of any, waits for a message (#78).
	ownDevice, _ := Config_deviceKey(state.config)
	unchecked :=
		forward ||
		envelope.senderId != keys.ownUserID ||
		chainDevice != ownDevice ||
		signedBy.deviceKey != ownDevice
	chain := KeyStoreRoomChain {
		roomID       = roomID,
		epoch        = envelope.epoch,
		senderUserID = envelope.senderId,
		chainID      = envelope.chainId,
		deviceKey    = roomChainDevice(chainDevice, sender.accountKey),
		startIndex   = distribution.startIndex,
		chainKey     = distribution.chainKey,
		unchecked    = unchecked,
		envelopeID   = envelope.id,
		forwarderID  = envelope.forwarderId,
	}
	defer crypto.zero_explicit(&chain, size_of(chain))
	store = State_roomChainStore(state, serverID)
	if store == nil || !KeyStore_addRoomChain(store, chain) {
		return .Duplicate, .None
	}
	if unchecked {
		return .Unchecked, .None
	}
	return .Stored, .None
}

// Keeps envelope (cleared) until the log or the devices of accounts have moved on.
@(private = "file")
State_roomChainsHoldEnvelope :: proc(
	state: ^State,
	serverID: int,
	envelope: ^common.RoomKeyEnvelope,
) {
	room := State_roomChainRoom(state, serverID, envelope.roomId)
	append(&room.pendingEnvelopes, envelope^)
	envelope^ = {}
}

// Compares the entry of the member log that envelope names, under a good signature by a device of
// signerID, with the one that this client was shown (D35). isSettled: there is nothing to take, and
// outcome says why.
//
// Another one by a device that counts means different logs, and the room fails. A removed device
// can sign what it likes, so its envelope is only refused. Which of the two it is may not be known
// yet.
@(private = "file")
State_roomChainsCheckLogHash :: proc(
	state: ^State,
	serverID: int,
	envelope: ^common.RoomKeyEnvelope,
	signerID: int,
	device: MessageDeviceState,
) -> (
	outcome: RoomChainKeyOutcome,
	isSettled: bool,
) {
	if device == .Waiting {
		// A list that the signer names is missing: nothing is sealed to the account until it is
		// here.
		_ = State_messageSignerWaits(state, serverID, signerID, envelope.signer)
	}
	logHash, ok := State_roomLogHashAt(state, serverID, envelope.roomId, envelope.epoch)
	if envelope.logHash == {} || (ok && logHash == envelope.logHash) {
		return .Stored, false
	}
	switch device {
	case .Waiting:
		State_roomChainsHoldEnvelope(state, serverID, envelope)
		return .Pending, true
	case .Removed, .AccountKeyRemoved:
		State_roomChainsReject(
			state,
			serverID,
			envelope.roomId,
			{envelope.epoch, envelope.senderId, envelope.chainId},
			envelope.id,
			envelope.forwarderId,
			"a removed device names another member list",
		)
	case .Current:
		State_roomLogDiffers(state, serverID, envelope.roomId, envelope.epoch)
	}
	return .Failed, true
}

// ServerRoomKeyEnvelope (live) or one page of ServerRoomKeys: takes the envelopes and clears
// the event's array. A page that says more follow fetches the next.
State_receiveRoomKeys :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	if State_selectedTransportIndexForServerID(state^, event.serverID) < 0 {
		return
	}
	serverID := event.serverID
	page := event.kind == .RoomKeysReceived
	State_roomChainsTakeEnvelopes(state, serverID, event.roomKeyEnvelopes[:], isLive = !page)
	for &envelope in event.roomKeyEnvelopes {
		common.RoomKeyEnvelope_deinit(&envelope)
	}
	lastID := 0
	if len(event.roomKeyEnvelopes) > 0 {
		lastID = event.roomKeyEnvelopes[len(event.roomKeyEnvelopes) - 1].id
	}
	clear(&event.roomKeyEnvelopes)
	if !page {
		return
	}
	roomID := event.roomID
	room := State_roomChainRoom(state, serverID, roomID)
	room.keysFetching = false
	if event.hasOlder && lastID > 0 {
		if State_roomChainsHistoryComes(state, serverID, room, State_roomChainsNowMS(state)) {
			// The fetch began before the first of them was here, and the other pages would bring
			// what comes anyway (#79). If a message still waits after that, it goes on from here.
			room.historyFollowUp = true
			room.fetchResumeID = lastID
			return
		}
		State_roomChainsFetchKeys(state, serverID, roomID, lastID)
		return
	}
	room.keysFetched = true
	room.fetchResumeID = 0
	// #285: the fetch is answered. The pause and the count of failures end with it, unless
	// messages wait too: their chain's distribution shares both, and only a pause that stays set
	// makes State_roomChainsRetrySetup try it again.
	if len(room.queued) == 0 {
		room.setupRetry = {}
	} else {
		E2EERetry_sooner(&room.setupRetry, State_e2eeNowMS(state), rand.float64())
	}
	// Some of what waits is settled by that: no key was there for it (State_roomKeyNeverComes).
	State_messageSyncRecheck(state, serverID, .Room, roomID)
	State_roomChainsFollowUp(state, serverID, roomID)
}

// Opens envelopes (borrowed; one that waits for the log is moved out) and follows up: at the end of
// the frame the store is saved and waiting messages reopen, and an acknowledged distribution of
// this session's own chain lets its queue go out.
@(private = "file")
State_roomChainsTakeEnvelopes :: proc(
	state: ^State,
	serverID: int,
	envelopes: []common.RoomKeyEnvelope,
	isLive: bool,
) {
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	stored := false
	rooms := make([dynamic]int, 0, 4, context.temp_allocator)
	for &envelope in envelopes {
		roomID := envelope.roomId
		ref := RoomChainRef{envelope.epoch, envelope.senderId, envelope.chainId}
		forwarderID := envelope.forwarderId
		if envelope.senderId == keys.ownUserID && forwarderID == 0 {
			// The server's echo of this session's distribution: the chain may be used.
			if room := State_findRoomChains(state, serverID, roomID);
			   room != nil &&
			   room.hasSending &&
			   room.distribution == .Sent &&
			   room.sendingEpoch == envelope.epoch &&
			   room.sending.chainID == envelope.chainId {
				room.distribution = .Stored
				room.deviceRefusedAt = 0
			}
		}
		outcome, openErr := State_roomChainsTakeEnvelope(state, serverID, keys, &envelope)
		stored = stored || outcome == .Stored
		if isLive && (outcome == .Stored || outcome == .Unchecked) {
			State_roomChainsNoteHistory(state, serverID, roomID, ref.epoch)
		}
		State_roomChainNote(
			state,
			{
				kind = .Key,
				serverID = serverID,
				roomID = roomID,
				ref = ref,
				outcome = outcome,
				error = openErr,
				forwarderID = forwarderID,
			},
		)
		if !slice.contains(rooms[:], roomID) {
			append(&rooms, roomID)
		}
	}
	if stored {
		State_e2eeSaveLater(state, serverID)
	}
	for roomID in rooms {
		State_roomChainsReopenLater(state, serverID, roomID)
		State_roomChainsPump(state, serverID, roomID)
	}
}

// The verified log of roomID changed (or failed): envelopes and messages that waited for it
// are looked at again, and sends continue (a new epoch starts a new chain).
State_roomChainsLogChanged :: proc(state: ^State, serverID, roomID: int) {
	// Encrypted voice (protocol 21) follows the same verified log.
	defer State_voiceE2EELogChanged(state, serverID, roomID)
	State_roomChainsRetryEnvelopes(state, serverID, roomID)
	State_roomChainsReopenLater(state, serverID, roomID)
	State_roomChainsAnswerPending(state, serverID, roomID)
	State_roomChainsPump(state, serverID, roomID)
}

// Looks at the envelopes again that waited for the log or for the device that signed them.
@(private = "file")
State_roomChainsRetryEnvelopes :: proc(state: ^State, serverID, roomID: int) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || len(room.pendingEnvelopes) == 0 {
		return
	}
	waiting := room.pendingEnvelopes
	room.pendingEnvelopes = nil
	// Nearly all of them came live before the log did.
	State_roomChainsTakeEnvelopes(state, serverID, waiting[:], isLive = true)
	for &envelope in waiting {
		common.RoomKeyEnvelope_deinit(&envelope)
	}
	delete(waiting)
}

// ── Answering key requests ───────────────────────────────────────

// ServerRoomKeyRequest: requesterUserID met a message of senderUserID's chain chainID in epoch
// without its key, on the device requesterDevice. It is sealed for that device alone. From join
// rooms: when that chain is this account's and the verified log shows the requester as a member of
// that epoch. Full history rooms (protocol 20): any chain this profile holds, to a current member
// (State_roomChainsAnswer).
State_receiveRoomKeyRequest :: proc(
	state: ^State,
	serverID, roomID, epoch, senderUserID, requesterUserID: int,
	requesterDevice: common.DevicePublicKeyBytes,
	chainID: common.ChainID,
) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 || requesterDevice == {} {
		return
	}
	State_roomChainsAnswer(
		state,
		serverID,
		roomID,
		RoomChainAnswer {
			epoch = epoch,
			senderUserID = senderUserID,
			chainID = chainID,
			requesterUserID = requesterUserID,
			requesterDevice = requesterDevice,
		},
	)
}

// Full history (design 6.6): this account signed the Add of newcomerUserID, which made
// joinedEpoch. Every chain this profile holds from before it is to be sealed to the newcomer, one
// envelope per chain (its own as SenderKey, the others as RoomKeyForward), the newest first,
// because the newcomer looks at the newest messages first. State_roomChainsForwardSome does it.
// Nothing happens in a From join room, or when the newcomer is no longer a member.
State_roomChainsForwardHistory :: proc(
	state: ^State,
	serverID, roomID, newcomerUserID, joinedEpoch: int,
) {
	log := State_findRoomLog(state, serverID, roomID)
	if log == nil ||
	   log.status != .Verified ||
	   log.state.historyVisibility != .Full ||
	   !common.RoomLogState_isMember(log.state, newcomerUserID) ||
	   newcomerUserID == State_selfUserID(state, serverID) {
		return
	}
	store := State_roomChainStore(state, serverID)
	if store == nil {
		return
	}
	refs := make([dynamic]RoomChainRef, 0, 8)
	for chain in store.roomChains {
		if chain.roomID == roomID && chain.epoch < joinedEpoch {
			append(&refs, RoomChainRef{chain.epoch, chain.senderUserID, chain.chainID})
		}
	}
	State_roomChainsSortByAge(state, serverID, roomID, refs[:])
	room := State_roomChainRoom(state, serverID, roomID)
	for &forwards, index in room.forwards {
		if forwards.newcomerUserID == newcomerUserID {
			// Removed and added again: the new list has all of the old one.
			delete(forwards.refs)
			ordered_remove(&room.forwards, index)
			break
		}
	}
	if len(refs) == 0 {
		delete(refs)
		return
	}
	append(
		&room.forwards,
		RoomChainForwards{newcomerUserID, State_roomChainsNowMS(state), refs},
	)
}

// Sorts refs, which are in the order of the key store, the oldest first. No chain says when it was
// begun. The messages in memory do for theirs, and they are the newest page or more; the others go
// by epoch, and within one in the order in which this client got them. A client that was forwarded
// them itself got them the newest first, so there it is the wrong way round, but not for the newest
// page.
@(private = "file")
State_roomChainsSortByAge :: proc(
	state: ^State,
	serverID, roomID: int,
	refs: []RoomChainRef,
) {
	newest := make(map[RoomChainRef]int, context.temp_allocator)
	if cache := State_roomCache(state, serverID, roomID); cache != nil {
		for entry in cache.messages {
			header := entry.security.header
			ref := RoomChainRef{header.epoch, entry.senderId, header.chainID}
			newest[ref] = max(newest[ref], entry.id)
		}
	}
	Aged :: struct {
		ref:       RoomChainRef,
		messageID: int, // 0: none in memory
	}
	aged := make([]Aged, len(refs), context.temp_allocator)
	for ref, index in refs {
		aged[index] = {ref, newest[ref]}
	}
	slice.stable_sort_by(aged, proc(a, b: Aged) -> bool {
		if a.messageID != b.messageID {
			return a.messageID < b.messageID
		}
		return a.ref.epoch < b.ref.epoch
	})
	for one, index in aged {
		refs[index] = one.ref
	}
}

RoomChainRoom_dropForwards :: proc(room: ^RoomChainRoom) {
	for &forwards in room.forwards {
		delete(forwards.refs)
	}
	clear(&room.forwards)
}

// Whether roomID's forwards can go on now. Nothing is sealed while the connection is lost, the log
// is not as far as the server's, or a removed device could still sign something in the room (D34).
// Nor while the log does not have this device: the server takes no envelope from it, and what it
// refused would be gone from the list.
@(private = "file")
State_roomChainsMayForward :: proc(state: ^State, serverID: int, room: ^RoomChainRoom) -> bool {
	if len(room.forwards) == 0 || !State_isServerConnected(state, serverID) {
		return false
	}
	log := State_findRoomLog(state, serverID, room.roomID)
	return(
		log != nil &&
		log.status == .Verified &&
		log.state.version >= log.serverHead &&
		!State_roomWaits(state, serverID, room.roomID) &&
		len(State_roomLogOwnDeviceNote(state, serverID, room.roomID)) == 0 \
	)
}

// Seals the next forwards of roomID, at most budget^, one for each newcomer in turn.
@(private = "file")
State_roomChainsForwardSome :: proc(state: ^State, serverID, roomID: int, budget: ^int) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || len(room.forwards) == 0 {
		return
	}
	if log := State_findRoomLog(state, serverID, roomID); log != nil && log.status == .Failed {
		RoomChainRoom_dropForwards(room)
		return
	}
	if !State_roomChainsMayForward(state, serverID, room) {
		return
	}
	waiting := 0
	for budget^ > 0 && waiting < len(room.forwards) {
		room.forwardTurn %= len(room.forwards)
		forwards := &room.forwards[room.forwardTurn]
		newcomerUserID := forwards.newcomerUserID
		log := State_findRoomLog(state, serverID, roomID)
		if len(forwards.refs) == 0 ||
		   !common.RoomLogState_isMember(log.state, newcomerUserID) {
			delete(forwards.refs)
			ordered_remove(&room.forwards, room.forwardTurn)
			waiting = 0
			continue
		}
		room.forwardTurn += 1
		if _, waits := State_roomRequesterKeys(state, serverID, newcomerUserID); waits {
			ids := [1]int{newcomerUserID}
			State_e2eeRequestUserKeys(state, serverID, ids[:])
			waiting += 1
			continue
		}
		waiting = 0
		answer := RoomChainAnswer {
			requesterUserID = newcomerUserID,
		}
		ref := pop(&forwards.refs)
		answer.epoch, answer.senderUserID, answer.chainID = ref.epoch, ref.senderUserID, ref.chainID
		if State_roomChainsAnsweredSince(state, serverID, room, answer, forwards.sinceMS) {
			continue
		}
		budget^ -= 1
		State_roomChainsAnswer(state, serverID, roomID, answer)
		room = State_findRoomChains(state, serverID, roomID)
	}
}

// Whether every device of the newcomer asked for answer's chain and got it while it waited to be
// forwarded.
@(private = "file")
State_roomChainsAnsweredSince :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomChainRoom,
	answer: RoomChainAnswer,
	sinceMS: i64,
) -> bool {
	recipients := State_roomKeyRecipientsFor(
		state,
		serverID,
		room.roomID,
		answer.requesterUserID,
		answer.requesterDevice,
	)
	for recipient in recipients {
		wanted := answer
		wanted.requesterDevice = recipient.deviceKey
		isAnswered := false
		for done in room.answered {
			if done.answer == wanted && !done.refused && done.atMS >= sinceMS {
				isAnswered = true
				break
			}
		}
		if !isAnswered {
			return false
		}
	}
	return len(recipients) > 0
}

// A member of serverID's encrypted rooms came online (presence): the chains this session still
// waits for are asked for again, since that member may hold them: in a Full history room any chain,
// in others their own.
// Another device of this account is such a member too (State_receiveAccountDevices).
State_roomChainsMemberOnline :: proc(state: ^State, serverID, userID: int) {
	if userID <= 0 {
		return
	}
	rooms := make([dynamic]int, 0, 4)
	defer delete(rooms)
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			if len(room.requested) == 0 {
				continue
			}
			log := State_findRoomLog(state, serverID, room.roomID)
			if log == nil ||
			   log.status != .Verified ||
			   !common.RoomLogState_isMember(log.state, userID) {
				continue
			}
			before := len(room.requested)
			if log.state.historyVisibility == .Full {
				clear(&room.requested)
			}
			for index := len(room.requested) - 1; index >= 0; index -= 1 {
				if room.requested[index].senderUserID == userID {
					unordered_remove(&room.requested, index)
				}
			}
			if len(room.requested) < before {
				append(&rooms, room.roomID)
			}
		}
	}
	for roomID in rooms {
		State_roomChainsFollowUp(state, serverID, roomID)
	}
}

@(private = "file")
RoomChainMayHave :: enum u8 {
	No,
	Yes,
	// Not as far as this client has the log, which is not as far as the server has it.
	LogBehind,
}

// Whether the requester may have answer's chain, by the verified log and what this profile knows of
// devices. See the top of this file.
@(private = "file")
State_roomChainsMayAnswer :: proc(
	state: ^State,
	serverID, roomID: int,
	answer: RoomChainAnswer,
) -> RoomChainMayHave {
	log := State_findRoomLog(state, serverID, roomID)
	selfUserID := State_selfUserID(state, serverID)
	userID, deviceKey := answer.requesterUserID, answer.requesterDevice
	ownDevice, hasDevice := Config_deviceKey(state.config)
	if !hasDevice ||
	   answer.senderUserID <= 0 ||
	   (userID == selfUserID && (deviceKey == {} || deviceKey == ownDevice)) {
		return .No
	}
	if log == nil || log.status == .Unknown || log.status == .Loading {
		return .LogBehind
	}
	if log.status != .Verified {
		return .No
	}
	otherwise := RoomChainMayHave.No
	if log.state.version < log.serverHead {
		otherwise = .LogBehind
	}
	countsNow :=
		deviceKey == {} || State_roomDeviceCounts(state, serverID, roomID, userID, deviceKey)
	switch {
	case log.state.historyVisibility == .Full:
		// Any chain whose sender was a member of its epoch, to any current member.
		if countsNow &&
		   common.RoomLogState_isMember(log.state, userID) &&
		   roomLogMembershipsInclude(log.memberships[:], answer.senderUserID, answer.epoch) {
			return .Yes
		}
		return otherwise
	case answer.senderUserID != selfUserID:
		// From join: only this account's own chains,
		return .No
	case userID == selfUserID:
		// to its other devices,
		return countsNow ? .Yes : otherwise
	case State_deviceIsRemoved(state, serverID, userID, deviceKey):
		return .No
	case answer.epoch > log.state.version:
		return otherwise
	}
	// and to a member of that epoch, on a device that the log had then.
	if roomLogMembershipsInclude(log.memberships[:], userID, answer.epoch) &&
	   common.RoomLogDeviceState_mayWriteAt(&log.state, userID, deviceKey, answer.epoch) {
		return .Yes
	}
	return .No
}

// Whether something can be sealed for userID, another member or this account's other devices, or
// has to wait for their keys.
@(private = "file")
State_roomRequesterKeys :: proc(
	state: ^State,
	serverID, userID: int,
) -> (
	canSeal: bool,
	waits: bool,
) {
	if State_ownDevicesAwaited(state, serverID) {
		return false, true
	}
	if userID == State_selfUserID(state, serverID) {
		ready := State_ownDevicesReady(state, serverID)
		return ready, !ready
	}
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	return info.canEncrypt, info.blockReason == .Pending
}

// Seals answer's chain to its requester, or records why not. See the top of this file for
// who may get what.
@(private = "file")
State_roomChainsAnswer :: proc(state: ^State, serverID, roomID: int, answer: RoomChainAnswer) {
	selfUserID := State_selfUserID(state, serverID)
	note := RoomChainNote {
		kind = .Answered,
		serverID = serverID,
		roomID = roomID,
		ref = {answer.epoch, answer.senderUserID, answer.chainID},
		peerID = answer.requesterUserID,
		outcome = .Refused,
	}
	room := State_roomChainRoom(state, serverID, roomID)
	nowMS := State_roomChainsNowMS(state)
	for done in room.answered {
		// #78: the same answer again only after a while, for a requester that rejected a copy;
		// at once when the server did not take the last one (protocol 49).
		if done.answer == answer &&
		   !done.refused &&
		   nowMS - done.atMS < ROOM_CHAIN_REANSWER_MS {
			return
		}
	}
	store := State_roomChainStore(state, serverID)
	mayHave := RoomChainMayHave.No
	if store != nil {
		mayHave = State_roomChainsMayAnswer(state, serverID, roomID, answer)
	}
	switch mayHave {
	case .Yes:
	case .LogBehind:
		// A member that waits for a key asks as soon as this account comes online, and a new device
		// as soon as the log has it, and nobody asks a second time. This session may not have the
		// log yet, or not that entry (State_roomChainsLogChanged).
		RoomChainRoom_addPendingAnswer(room, answer)
		return
	case .No:
		State_roomChainNote(state, note)
		return
	}
	own := answer.senderUserID == selfUserID
	held, found := KeyStore_roomChain(
		store,
		roomID,
		answer.epoch,
		answer.senderUserID,
		answer.chainID,
	)
	if !found {
		note.outcome = .NotHeld
		State_roomChainNote(state, note)
		return
	}
	chainDevice := held.deviceKey
	startIndex := held.startIndex
	chainKey := held.chainKey
	defer crypto.zero_explicit(&chainKey, size_of(chainKey))
	if state.roomChainForgeForwards {
		// Test only (the harness's `room-keys ROOM_ID forge-forwards on`): a random key in a
		// validly signed envelope, for the live proof's forged forward (#78).
		crypto.rand_bytes(chainKey[:])
	}
	// Nothing is given out while a removed device could still sign something in the room (D34), or
	// somebody may read there whom a lost one let in (D33).
	if State_roomWaits(state, serverID, roomID) {
		RoomChainRoom_addPendingAnswer(State_roomChainRoom(state, serverID, roomID), answer)
		return
	}
	canSeal, waits := State_roomRequesterKeys(state, serverID, answer.requesterUserID)
	if waits {
		ids := [1]int{answer.requesterUserID}
		State_e2eeRequestUserKeys(state, serverID, ids[:])
		RoomChainRoom_addPendingAnswer(State_roomChainRoom(state, serverID, roomID), answer)
		return
	}
	// The pin must be the identity the verified log names for the requester.
	verified := State_roomLogVerified(state, serverID, roomID)
	logHash, hasHash := State_roomLogHashAt(state, serverID, roomID, answer.epoch)
	requester, hasRequester := State_accountDevices(state, serverID, answer.requesterUserID).?
	if !canSeal ||
	   !hasHash ||
	   !hasRequester ||
	   verified.identities[answer.requesterUserID] != requester.accountKey {
		State_roomChainNote(state, note)
		return
	}
	if chainDevice == {} {
		chainDevice = common.DevicePublicKeyBytes(verified.identities[answer.senderUserID])
	}
	recipients := State_roomKeyRecipientsFor(
		state,
		serverID,
		roomID,
		answer.requesterUserID,
		answer.requesterDevice,
	)
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if len(recipients) == 0 || len(signingError) > 0 || !storeOK {
		State_roomChainNote(state, note)
		return
	}
	wrapFor := make([]common.EnvelopeRecipient, len(recipients), context.temp_allocator)
	for recipient, index in recipients {
		wrapFor[index] = recipient.wrapFor
	}
	binding := common.RoomKeyBinding{logHash, chainDevice}
	buffer := e2eeEnvelopeBufferMake(len(recipients), common.SENDER_KEY_DISTRIBUTION_SIZE)
	defer e2eeEnvelopeBufferFree(buffer)
	n: int
	err: common.E2EEError
	if own {
		n, err = common.sealSenderKeyDistribution(
			common.RoomKeyAADFields {
				serverIdentityPublicKey = e2ee.store.serverPublicKey,
				roomID = roomID,
				epoch = answer.epoch,
				senderUserID = selfUserID,
				chainID = answer.chainID,
				binding = binding,
			},
			startIndex,
			chainKey,
			wrapFor,
			signingKey,
			buffer[:],
		)
	} else {
		n, err = common.sealRoomKeyForward(
			common.RoomKeyForwardAADFields {
				serverIdentityPublicKey = e2ee.store.serverPublicKey,
				roomID = roomID,
				epoch = answer.epoch,
				senderUserID = answer.senderUserID,
				chainID = answer.chainID,
				forwarderUserID = selfUserID,
				recipientUserID = answer.requesterUserID,
				binding = binding,
			},
			startIndex,
			chainKey,
			wrapFor,
			signingKey,
			buffer[:],
		)
		note.forwarderID = selfUserID
	}
	if err != .None {
		note.error = err
		State_roomChainNote(state, note)
		return
	}
	sendError := State_sendRoomChainRequest(
		state,
		serverID,
		{
			kind = .KeyEnvelope,
			roomID = roomID,
			epoch = answer.epoch,
			senderUserID = own ? 0 : answer.senderUserID,
			chainID = answer.chainID,
			logHash = logHash,
			deviceKey = chainDevice,
			signer = common.MessageSigningKey_signer(signingKey),
			bytes = buffer[:n],
		},
	)
	if len(sendError) > 0 {
		State_roomChainNote(state, note)
		return
	}
	room = State_roomChainRoom(state, serverID, roomID)
	for recipient in recipients {
		// Each device by itself, because each asks by itself.
		done := answer
		done.requesterDevice = recipient.deviceKey
		RoomChainRoom_noteAnswered(room, done, nowMS)
	}
	note.outcome = .Stored
	State_roomChainNote(state, note)
}

@(private = "file")
RoomChainRoom_noteAnswered :: proc(room: ^RoomChainRoom, answer: RoomChainAnswer, nowMS: i64) {
	for &done in room.answered {
		if done.answer == answer {
			done.atMS = nowMS
			done.seals = done.refused ? done.seals + 1 : 1
			done.refused = false
			done.sent = true
			return
		}
	}
	append(
		&room.answered,
		RoomChainAnswered{answer = answer, atMS = nowMS, sent = true, seals = 1},
	)
}

// Requests that waited for a requester's key or the log (after keys arrived, the log changed, or a
// new session). A requester still Pending is fetched again unless that is under way: the fetch may
// have died with the last session, and sign-in no longer fetches every pinned bundle (#259).
@(private = "file")
State_roomChainsAnswerPending :: proc(state: ^State, serverID, roomID: int) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil ||
	   len(room.pendingAnswers) == 0 ||
	   State_roomWaits(state, serverID, roomID) {
		return
	}
	waiting := room.pendingAnswers
	room.pendingAnswers = nil
	defer delete(waiting)
	fetch := make([dynamic]int, 0, 4, context.temp_allocator)
	for answer in waiting {
		if _, waits := State_roomRequesterKeys(state, serverID, answer.requesterUserID); waits {
			room = State_roomChainRoom(state, serverID, roomID)
			RoomChainRoom_addPendingAnswer(room, answer)
			append(&fetch, answer.requesterUserID)
			continue
		}
		State_roomChainsAnswer(state, serverID, roomID, answer)
	}
	if len(fetch) > 0 {
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
	}
}

// ── Sending ──────────────────────────────────────────────────────

// Why roomID's composer cannot send, or "" when it can (now or once encryption is set up).
State_roomChainsComposerNote :: proc(state: ^State, serverID, roomID: int) -> string {
	log := State_findRoomLog(state, serverID, roomID)
	if log == nil {
		return ""
	}
	switch log.status {
	case .Failed:
		return ROOM_LOG_CHANGED_WARNING
	case .Unknown, .Loading:
		return ""
	case .Verified:
	}
	if log.state.version == 0 {
		return ROOM_LOG_NOT_SET_UP_NOTE
	}
	if !common.RoomLogState_isMember(log.state, State_selfUserID(state, serverID)) {
		return ROOM_NOT_A_LOG_MEMBER_NOTE
	}
	return State_roomLogOwnDeviceNote(state, serverID, roomID)
}

// What State_roomChainsSend did with a message.
RoomChainSendOutcome :: enum u8 {
	Refused, // Not taken; errorMessage says why
	// Taken, but it cannot be sent at all: it is back in the draft with its files already, and
	// the reason is the chat status
	GivenBack,
	Queued, // Waiting for the chain
	Sent,
}

// Queues content (borrowed) for roomID and sends what can go. The caller takes the text out of
// the room's draft before this, because GivenBack puts it there again. attachments (protocol
// 27, borrowed) are the sealed entries of the files it lists (State_attachmentsForMessage).
State_roomChainsSend :: proc(
	state: ^State,
	serverID, roomID: int,
	content: string,
	attachments: []common.SealedAttachment = nil,
) -> (
	outcome: RoomChainSendOutcome,
	errorMessage: string,
) {
	if note := State_roomChainsComposerNote(state, serverID, roomID); len(note) > 0 {
		return .Refused, note
	}
	room := State_roomChainRoom(state, serverID, roomID)
	givenBack := room.givenBack
	append(
		&room.queued,
		RoomChainQueued {
			content = strings.clone(content),
			attachments = sealedAttachments_clone(attachments),
		},
	)
	State_roomChainsRetrySooner(state, serverID, room)
	State_roomChainsPump(state, serverID, roomID)
	room = State_roomChainRoom(state, serverID, roomID)
	switch {
	case room.givenBack != givenBack:
		return .GivenBack, ""
	case len(room.queued) > 0:
		State_setChatStatus(state, State_settingUpText(state, serverID))
		return .Queued, ""
	}
	return .Sent, ""
}

// Queues an edit of messageID (its client message ID original) to content (borrowed) for
// roomID (#76 M2) and sends what can go: the edit takes the next index of this session's
// current chain, which is started and distributed first when needed, exactly as for a new
// message. "" when it is queued or sent, else why not (temp or static).
State_roomChainsSendEdit :: proc(
	state: ^State,
	serverID, roomID, messageID: int,
	original: common.ClientMessageID,
	content: string,
	forge := false,
) -> string {
	if note := State_roomChainsComposerNote(state, serverID, roomID); len(note) > 0 {
		return note
	}
	room := State_roomChainRoom(state, serverID, roomID)
	givenBack := room.givenBack
	append(
		&room.queued,
		RoomChainQueued {
			content = strings.clone(content),
			editMessageID = messageID,
			editOriginal = original,
			forge = forge,
		},
	)
	State_roomChainsRetrySooner(state, serverID, room)
	State_roomChainsPump(state, serverID, roomID)
	room = State_roomChainRoom(state, serverID, roomID)
	if room.givenBack != givenBack {
		// It cannot be sent at all: the caller still has the text.
		return strings.clone(state.chat_status_message, context.temp_allocator)
	}
	if len(room.queued) > 0 {
		State_setChatStatus(state, State_settingUpText(state, serverID))
	}
	return ""
}

// The user sent another message: what the room waits for is tried again soon (#285).
@(private = "file")
State_roomChainsRetrySooner :: proc(state: ^State, serverID: int, room: ^RoomChainRoom) {
	nowMS := State_e2eeNowMS(state)
	E2EERetry_sooner(&room.setupRetry, nowMS, rand.float64())
	if log := State_findRoomLog(state, serverID, room.roomID); log != nil {
		E2EERetry_sooner(&log.fetchRetry, nowMS, rand.float64())
	}
	State_e2eeRetrySooner(state, serverID)
}

// Moves what is queued for roomID along: starts and distributes a chain when needed, sends the
// queue once the distribution is stored, and gives the queue back to the draft when sending is
// not possible at all. Nothing is asked for during the pause after a refusal (#285), and nothing
// goes out while a removed device could still sign something in the room (D34).
State_roomChainsPump :: proc(state: ^State, serverID, roomID: int) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || len(room.queued) == 0 || !State_isServerConnected(state, serverID) {
		return
	}
	log := State_findRoomLog(state, serverID, roomID)
	if log == nil || log.status == .Unknown {
		State_requestRoomLog(state, serverID, roomID)
		return
	}
	if log.status == .Loading {
		return
	}
	if note := State_roomChainsComposerNote(state, serverID, roomID); len(note) > 0 {
		State_roomChainsRefuseQueue(state, serverID, roomID, note)
		return
	}
	if State_roomWaits(state, serverID, roomID) ||
	   State_ownKeyOutdated(state, serverID) {
		return
	}
	epoch := log.state.version
	now := time.time_to_unix(time.now())
	removals := State_roomLogKnownRemovals(state, serverID, roomID)
	room = State_findRoomChains(state, serverID, roomID)
	if room.hasSending &&
	   (room.sendingEpoch != epoch ||
			   room.sendingRemovals != removals ||
			   common.SenderChain_needsReplacement(room.sending, now)) {
		RoomChainRoom_dropSending(room)
	}
	if !room.hasSending {
		if errorMessage := State_roomChainsStartChain(state, serverID, roomID, epoch, now);
		   len(errorMessage) > 0 {
			State_roomChainsRefuseQueue(state, serverID, roomID, errorMessage)
			return
		}
		room = State_findRoomChains(state, serverID, roomID)
		room.sendingRemovals = removals
	}
	switch room.distribution {
	case .None:
		if room.ownKeyDueMS == 0 && !E2EERetry_paused(room.setupRetry, State_e2eeNowMS(state)) {
			State_roomChainsDistribute(state, serverID, roomID)
		}
		return
	case .Sealing, .Sent:
		return
	case .Stored:
	}
	State_roomChainsSendQueued(state, serverID, roomID, now)
}

// A new chain for this session in epoch; its start key is kept like a received chain so this
// profile reads its own messages later.
@(private = "file")
State_roomChainsStartChain :: proc(
	state: ^State,
	serverID, roomID, epoch: int,
	now: i64,
) -> string {
	chain, ok := common.SenderChain_create(now)
	if !ok {
		return "Could not prepare encryption"
	}
	defer common.SenderChain_wipe(&chain)
	store := State_roomChainStore(state, serverID)
	selfUserID := State_selfUserID(state, serverID)
	if store == nil || selfUserID <= 0 {
		return NOT_CONNECTED_MESSAGE
	}
	deviceKey, _ := Config_deviceKey(state.config)
	ownKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	kept := KeyStoreRoomChain {
		roomID       = roomID,
		epoch        = epoch,
		senderUserID = selfUserID,
		chainID      = chain.chainID,
		deviceKey    = roomChainDevice(deviceKey, ownKey),
		chainKey     = chain.startKey,
	}
	defer crypto.zero_explicit(&kept, size_of(kept))
	if KeyStore_addRoomChain(store, kept) {
		State_roomChainSaveStore(state, serverID)
	}
	room := State_roomChainRoom(state, serverID, roomID)
	room.sending = chain
	room.hasSending = true
	room.sendingEpoch = epoch
	room.distribution = .None
	return ""
}

// Seals the current chain for every device in the room (State_roomKeyRecipients) and sends it.
// Members whose keys are still being fetched hold it back.
@(private = "file")
State_roomChainsDistribute :: proc(state: ^State, serverID, roomID: int) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || !room.hasSending {
		return
	}
	leftOut := make([dynamic]int, 0, len(room.refusals), context.temp_allocator)
	for refusal in room.refusals {
		if refusal.leftOut {
			append(&leftOut, refusal.userID)
		}
	}
	recipients, waits, ok := State_roomKeyRecipients(state, serverID, roomID, true, leftOut[:])
	logHash, hasHash := State_roomLogHashAt(state, serverID, roomID, room.sendingEpoch)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if !ok || !hasHash || !storeOK {
		State_roomChainsRefuseQueue(state, serverID, roomID, ROOM_NO_ENCRYPTION_KEY_NOTE)
		return
	}
	if len(signingError) > 0 {
		State_roomChainsRefuseQueue(state, serverID, roomID, signingError)
		return
	}
	if waits {
		return
	}
	room = State_findRoomChains(state, serverID, roomID)
	ownDevice, _ := Config_deviceKey(state.config)
	task := KeySealChain {
		fields = {
			serverIdentityPublicKey = e2ee.store.serverPublicKey,
			roomID = roomID,
			epoch = room.sendingEpoch,
			senderUserID = State_selfUserID(state, serverID),
			chainID = room.sending.chainID,
			binding = {logHash, ownDevice},
		},
		chainKey = room.sending.startKey,
	}
	defer crypto.zero_explicit(&task, size_of(task))
	room.distribution = .Sealing
	State_sealKey(state, serverID, roomID, task, recipients[:], signingKey)
}

// The current chain's envelope is sealed. Nothing of it is used when the room has moved on to
// another chain meanwhile, or the pump has to look at it again. That can only be when a thread
// sealed it: otherwise it is the pump that is asking, and calling it again would never end.
State_roomChainsDistributionSealed :: proc(state: ^State, job: ^KeySealJob) {
	serverID, roomID := job.serverID, job.roomID
	fields := job.task.(KeySealChain).fields
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil ||
	   !room.hasSending ||
	   room.distribution != .Sealing ||
	   room.sending.chainID != fields.chainID {
		return
	}
	room.distribution = .None
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil ||
	   verified.version != room.sendingEpoch ||
	   State_roomLogKnownRemovals(state, serverID, roomID) != room.sendingRemovals ||
	   State_roomWaits(state, serverID, roomID) {
		if job.isDone {
			State_roomChainsPump(state, serverID, roomID)
		}
		return
	}
	if job.err != .None {
		State_roomChainsRefuseQueue(state, serverID, roomID, "Could not encrypt the room key")
		return
	}
	sendError := State_sendRoomChainRequest(
		state,
		serverID,
		{
			kind = .KeyEnvelope,
			roomID = roomID,
			epoch = fields.epoch,
			chainID = fields.chainID,
			logHash = fields.logHash,
			deviceKey = fields.chainDeviceKey,
			signer = common.MessageSigningKey_signer(job.signingKey),
			bytes = job.envelope[:job.length],
		},
	)
	room = State_findRoomChains(state, serverID, roomID)
	if len(sendError) > 0 {
		// The chain stays, and goes out after a pause or in the next session (a chain whose
		// distribution was never acknowledged is dropped with its session).
		E2EERetry_failed(&room.setupRetry, State_e2eeNowMS(state), rand.float64())
		return
	}
	room.distribution = .Sent
	room.distributionSeals += 1
	clear(&room.sealedTo)
	room.sealedToOwnOthers = false
	for recipient in job.recipients {
		if !slice.contains(room.sealedTo[:], recipient.userID) {
			append(&room.sealedTo, recipient.userID)
		}
		if recipient.userID == fields.senderUserID && recipient.deviceKey != fields.chainDeviceKey {
			room.sealedToOwnOthers = true
		}
	}
	State_roomChainsNoteLeftOut(state, serverID, room)
}

// Remembers for the user which members a refused distribution now went out without: their key is
// not usable, or the server refused it SEAL_TRIES_MAX times.
@(private = "file")
State_roomChainsNoteLeftOut :: proc(state: ^State, serverID: int, room: ^RoomChainRoom) {
	delete(room.leftOutNote)
	room.leftOutNote = ""
	names := make([dynamic]string, 0, 4, context.temp_allocator)
	for refusal in room.refusals {
		if !slice.contains(room.sealedTo[:], refusal.userID) {
			append(&names, State_e2eeUserName(state, serverID, refusal.userID))
		}
	}
	if len(names) == 0 {
		return
	}
	shown := names[:min(len(names), ROOM_KEY_LEFT_OUT_NAMES_MAX)]
	who := common.namesInText(shown)
	if len(names) > len(shown) {
		who = fmt.tprintf("%s and %d more", who, len(names) - len(shown))
	}
	room.leftOutNote = fmt.aprintf(ROOM_KEY_LEFT_OUT_FORMAT, who)
}

// ServerSealRefused of a room key envelope (protocol 49): the server stored nothing, because wraps
// for the accounts userIds name outdated keys. It names the chain, which is the one this session
// is distributing now, or one it sealed to a requester. Anything else changes nothing.
State_roomChainsSealRefused :: proc(
	state: ^State,
	serverID: int,
	refused: common.ServerSealRefusedPayload,
) {
	room := State_findRoomChains(state, serverID, refused.roomId)
	if room == nil {
		return
	}
	if room.hasSending &&
	   room.distribution == .Sent &&
	   room.sendingEpoch == refused.epoch &&
	   room.sending.chainID == refused.chainId {
		State_roomChainsDistributionRefused(state, serverID, room, refused.userIds[:])
		return
	}
	State_roomChainsAnswerRefused(state, serverID, room, refused)
}

@(private = "file")
State_roomChainsDistributionRefused :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomChainRoom,
	userIDs: []int,
) {
	// No message was sent on the chain yet, so the same one is sealed again.
	room.distribution = .None
	roomID := room.roomID
	selfUserID := State_selfUserID(state, serverID)
	ownKeyWaits := false
	outdated := make([dynamic]int, 0, len(userIDs), context.temp_allocator)
	for userID in userIDs {
		if !slice.contains(room.sealedTo[:], userID) || slice.contains(outdated[:], userID) {
			continue
		}
		refusal := RoomChainRoom_countRefusal(room, userID)
		isLast :=
			refusal.count >= common.SEAL_TRIES_MAX ||
			(userID != selfUserID && room.distributionSeals >= ROOM_CHAIN_DISTRIBUTION_SEALS_MAX)
		if userID == selfUserID && isLast && !room.sealedToOwnOthers {
			// Sent again now, the bundle would be refused like before.
			ownKeyWaits = true
			continue
		}
		// This account itself: without its other devices, which may be the ones that are refused.
		refusal.leftOut ||= isLast
		append(&outdated, userID)
	}
	if ownKeyWaits {
		room.ownKeyWaits += 1
		if room.ownKeyWaits > ROOM_OWN_KEY_WAITS_MAX {
			State_roomChainsRefuseQueue(state, serverID, roomID, ROOM_OWN_KEY_REFUSED_TEXT)
			return
		}
		room.ownKeyDueMS = State_e2eePublishLater(state, serverID)
		// The others' bundles are fetched meanwhile.
		State_e2eeKeysOutdated(state, serverID, outdated[:])
		return
	}
	if len(outdated) == 0 {
		// It names nobody this envelope was for. There is nothing to do better, so the next try
		// waits like after any other refusal (State_roomChainsRetrySetup).
		E2EERetry_failed(&room.setupRetry, State_e2eeNowMS(state), rand.float64())
		return
	}
	State_e2eeKeysOutdated(state, serverID, outdated[:])
	State_roomChainsPump(state, serverID, roomID)
}

@(private = "file")
State_roomChainsAnswerRefused :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomChainRoom,
	refused: common.ServerSealRefusedPayload,
) {
	outdated := make([dynamic]int, 0, 4, context.temp_allocator)
	for &done in room.answered {
		if !done.sent ||
		   done.answer.epoch != refused.epoch ||
		   done.answer.chainID != refused.chainId ||
		   !slice.contains(refused.userIds[:], done.answer.requesterUserID) {
			continue
		}
		done.sent = false
		// After the last try it is dropped: a later request of the same account starts over.
		done.refused = done.seals < common.SEAL_TRIES_MAX
		if done.refused {
			RoomChainRoom_addPendingAnswer(room, done.answer)
			append(&outdated, done.answer.requesterUserID)
		}
	}
	if len(outdated) == 0 {
		return
	}
	roomID := room.roomID
	State_e2eeKeysOutdated(state, serverID, outdated[:])
	State_roomChainsAnswerPending(state, serverID, roomID)
}

// Seals and sends the queue with the current chain, in order. Each message takes the chain's
// next index before it is sealed, so a failure never gives an index back.
@(private = "file")
State_roomChainsSendQueued :: proc(state: ^State, serverID, roomID: int, now: i64) {
	room := State_findRoomChains(state, serverID, roomID)
	selfUserID := State_selfUserID(state, serverID)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if !storeOK || selfUserID <= 0 {
		return
	}
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if len(signingError) > 0 {
		State_roomChainsRefuseQueue(state, serverID, roomID, signingError)
		return
	}
	serverKey := e2ee.store.serverPublicKey
	sent := 0
	for len(room.queued) > 0 {
		if common.SenderChain_needsReplacement(room.sending, now) {
			// Used up: a new chain is distributed and the rest waits for it.
			RoomChainRoom_dropSending(room)
			State_roomChainsPump(state, serverID, roomID)
			break
		}
		item := room.queued[0]
		content := item.content
		send := RoomChainRequest {
			kind   = .SealedMessage,
			roomID = roomID,
			signer = common.MessageSigningKey_signer(signingKey),
		}
		// #76 M2: an edit is a sealed message whose plaintext names the original.
		replaces: Maybe(common.ClientMessageID)
		if item.editMessageID > 0 {
			send.kind = .SealedEdit
			send.messageID = item.editMessageID
			send.originalID = item.editOriginal
			replaces = item.editOriginal
		}
		// Protocol 27: outside the seal, only each file's blob ID and stored size.
		outer := make([]common.AttachmentRef, len(item.attachments), context.temp_allocator)
		for attachment, attachmentIndex in item.attachments {
			layout, _ := common.attachmentEncryptedLayout(attachment.size)
			outer[attachmentIndex] = {
				blobId = attachment.blobId,
				size   = layout.storedSize,
			}
		}
		send.attachments = outer
		if !common.generateRandomBytes(send.clientMessageID[:]) {
			break
		}
		index, messageKey, indexOK := common.SenderChain_nextMessageKey(&room.sending)
		if !indexOK {
			RoomChainRoom_dropSending(room)
			State_roomChainsPump(state, serverID, roomID)
			break
		}
		plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
		plaintextSize, encodeOK := common.encodeSealedMessagePlaintext(
			content,
			item.attachments[:],
			plaintext[:],
			replaces,
		)
		buffer: [common.SEALED_ROOM_MESSAGE_MAX_BYTES]u8
		n := 0
		sealErr := common.E2EEError.BadPlaintext
		if encodeOK {
			n, sealErr = common.sealRoomMessage(
				common.RoomMessageContext {
					serverIdentityPublicKey = serverKey,
					roomID = roomID,
					senderUserID = selfUserID,
					clientMessageID = send.clientMessageID,
				},
				common.RoomMessageHeader {
					epoch = room.sendingEpoch,
					chainID = room.sending.chainID,
					index = index,
				},
				messageKey,
				plaintext[:plaintextSize],
				signingKey,
				buffer[:],
			)
		}
		crypto.zero_explicit(&messageKey, size_of(messageKey))
		crypto.zero_explicit(&plaintext, size_of(plaintext))
		if sealErr != .None {
			State_roomChainsRefuseQueue(state, serverID, roomID, "Could not encrypt the message")
			break
		}
		if item.forge {
			// The live proof's forged edit: a signature the server must refuse.
			buffer[n - 1] ~= 0x01
		}
		send.bytes = buffer[:n]
		sendError := State_sendRoomChainRequest(state, serverID, send)
		room = State_findRoomChains(state, serverID, roomID)
		if len(sendError) > 0 {
			State_setChatStatus(state, sendError)
			break
		}
		append(
			&room.inFlight,
			RoomChainInFlight {
				clientMessageID = send.clientMessageID,
				epoch = room.sendingEpoch,
				chainID = room.sending.chainID,
				newestKnownID = State_newestKnownMessageID(state, serverID, false),
				item = item,
			},
		)
		ordered_remove(&room.queued, 0)
		sent += 1
	}
	if sent > 0 {
		State_roomChainNote(
			state,
			{kind = .QueueSent, serverID = serverID, roomID = roomID, count = sent},
		)
		room = State_findRoomChains(state, serverID, roomID)
		if room != nil && len(room.queued) == 0 {
			room.setupRetry = {}
			State_clearChatStatus(state)
			if len(room.leftOutNote) > 0 {
				State_setChatStatus(state, room.leftOutNote)
				delete(room.leftOutNote)
				room.leftOutNote = ""
			}
		}
	}
}

// Gives every queued message of roomID back to the room's draft with its files, in front of what
// is typed there, with why in the chat status. The chain is dropped. Messages in flight stay:
// the server answers each with its echo or a refusal that names it (protocol 42).
@(private = "file")
State_roomChainsRefuseQueue :: proc(state: ^State, serverID, roomID: int, reason: string) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil {
		return
	}
	RoomChainRoom_dropSending(room)
	room.setupRetry = {}
	items := room.queued
	room.queued = nil
	if len(items) > 0 {
		room.givenBack += 1
	}
	State_roomChainsReturnItems(state, serverID, roomID, items[:], reason)
	delete(items)
}

// Gives items (owned: freed here) back to roomID's draft with why in the chat status. #76 M2: an
// edit's text is not a new message, so it never goes into the draft.
@(private = "file")
State_roomChainsReturnItems :: proc(
	state: ^State,
	serverID, roomID: int,
	items: []RoomChainQueued,
	reason: string,
) {
	if len(items) == 0 {
		return
	}
	returned := make([dynamic]ReturnedMessage, 0, len(items), context.temp_allocator)
	for item in items {
		if item.editMessageID > 0 {
			continue
		}
		files := make([]SentFile, len(item.attachments), context.temp_allocator)
		for attachment, index in item.attachments {
			files[index] = {
				blobId = attachment.blobId,
				name   = attachment.name,
			}
		}
		append(
			&returned,
			ReturnedMessage {
				content = item.content,
				files = files,
				filesRefused = sentFilesRefused(reason),
			},
		)
	}
	if len(returned) > 0 {
		State_returnToDraft(state, serverID, roomID, 0, returned[:])
	}
	for &item in items {
		RoomChainQueued_deinit(&item)
	}
	State_setChatStatus(state, reason)
	State_roomChainNote(state, {kind = .QueueRefused, serverID = serverID, roomID = roomID})
}

// Whether the refusal reason of a message or an edit sealed on a chain is also about the chain:
// the server has seen its client message ID or its position (the refusal does not say which)
// before, so this session's count of used positions cannot be trusted, and sealing on with it
// could use a message key twice. No other refusal says anything about the chain. They are about
// the message's bytes, its files, or what this account may do in the room, and the position of
// a refused message is never used again, because sealing took it. "Room key is out of date" is
// about the epoch (State_roomChainsResendFrom).
roomChainRefusalDistrustsChain :: proc(reason: string) -> bool {
	return(
		reason == common.ROOM_MESSAGE_DUPLICATE_MESSAGE ||
		reason == common.MESSAGE_EDIT_DUPLICATE_MESSAGE \
	)
}

// Drops the chain chainID of roomID if it is still the one in use; what waits for its
// distribution goes on with a new chain.
@(private = "file")
State_roomChainsDistrustChain :: proc(
	state: ^State,
	serverID, roomID: int,
	chainID: common.ChainID,
) {
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil || !room.hasSending || room.sending.chainID != chainID {
		return
	}
	RoomChainRoom_dropSending(room)
	State_roomChainsPump(state, serverID, roomID)
}

// The room of serverID in which the sealed message clientMessageID is in flight, and its place
// there; nil when there is none, and for an edit.
State_roomChainsInFlight :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
) -> (
	^RoomChainRoom,
	int,
) {
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			for entry, index in room.inFlight {
				if entry.clientMessageID == clientMessageID && entry.editMessageID == 0 {
					return &room, index
				}
			}
		}
	}
	return nil, 0
}

// The server refused the sealed message clientMessageID (protocol 42). Returns whether it was
// in flight in a room of serverID.
State_roomChainsMessageRefused :: proc(
	state: ^State,
	serverID: int,
	clientMessageID: common.ClientMessageID,
	reason: string,
) -> bool {
	room, index := State_roomChainsInFlight(state, serverID, clientMessageID)
	if room == nil {
		return false
	}
	reason := reason
	if reason == common.ROOM_KEY_OUT_OF_DATE_MESSAGE {
		State_setChatStatus(state, reason)
		State_roomChainsResendFrom(state, serverID, room, index)
		return true
	}
	if reason == common.ROOM_DEVICE_UNKNOWN_MESSAGE {
		if RoomChainRoom_deviceRefused(room, room.inFlight[index].epoch) {
			State_roomChainsResendFrom(state, serverID, room, index)
			return true
		}
		reason = State_roomChainsDeviceText(state, serverID, room.roomID)
	}
	entry := room.inFlight[index]
	ordered_remove(&room.inFlight, index)
	items := [1]RoomChainQueued{entry.item}
	roomID := room.roomID
	State_roomChainsReturnItems(state, serverID, roomID, items[:], reason)
	if roomChainRefusalDistrustsChain(reason) {
		State_roomChainsDistrustChain(state, serverID, roomID, entry.chainID)
	}
	return true
}

// The server said of something sealed at epoch that this device is not in the member list
// (ROOM_DEVICE_UNKNOWN_MESSAGE). It is worth another try once the log has been fetched, but only as
// long as the log has grown since the last time: nobody but the server can add the device.
@(private = "file")
RoomChainRoom_deviceRefused :: proc(room: ^RoomChainRoom, epoch: int) -> (tryAgain: bool) {
	if epoch <= room.deviceRefusedAt {
		return false
	}
	room.deviceRefusedAt = epoch
	return true
}

// What the user reads after the last try (static).
@(private = "file")
State_roomChainsDeviceText :: proc(state: ^State, serverID, roomID: int) -> string {
	note := State_roomLogOwnDeviceNote(state, serverID, roomID)
	return len(note) > 0 ? note : ROOM_LOG_DEVICE_NOT_LISTED_TEXT
}

// Message index in flight was sealed with a room key the server no longer takes. It and the
// later messages of the same epoch, which the server refuses too, go again first, in order. An
// edit in flight waits for its own refusal (State_roomChainsEditRefused).
@(private = "file")
State_roomChainsResendFrom :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomChainRoom,
	index: int,
) {
	epoch := room.inFlight[index].epoch
	resend := make([dynamic]RoomChainQueued, 0, len(room.inFlight) - index + len(room.queued))
	for position := index; position < len(room.inFlight); {
		entry := room.inFlight[position]
		if entry.epoch != epoch || entry.editMessageID > 0 {
			position += 1
			continue
		}
		append(&resend, entry.item)
		ordered_remove(&room.inFlight, position)
	}
	append(&resend, ..room.queued[:])
	delete(room.queued)
	room.queued = resend
	// A newer epoch's chain stays: this refusal is older than it.
	if room.sendingEpoch == epoch {
		RoomChainRoom_dropSending(room)
	}
	// Its answer sends the queue, also when this client already knew the new epoch.
	State_requestRoomLog(state, serverID, room.roomID)
}

// The server's echo of a room message: one this session sent leaves the in-flight list.
State_roomChainsMessageEchoed :: proc(
	state: ^State,
	serverID, roomID, senderID: int,
	clientMessageID: common.ClientMessageID,
) {
	if senderID != State_selfUserID(state, serverID) {
		return
	}
	room := State_findRoomChains(state, serverID, roomID)
	if room == nil {
		return
	}
	for &entry, index in room.inFlight {
		if entry.clientMessageID == clientMessageID {
			RoomChainQueued_deinit(&entry.item)
			ordered_remove(&room.inFlight, index)
			return
		}
	}
}

// A ServerProtocolError on serverID that names no message by its ID. The refusal of a message
// goes to State_roomChainsMessageRefused, so here the two sentences about a room key can only
// answer a ClientRoomKeyEnvelope. "This room is not encrypted" can answer one too (or a request
// about a member log), and then no chain will ever be stored for the room. No refusal says
// which envelope it answers, so they apply to every room whose chain is being distributed.
// Messages wait in the queue until their chain is stored, so nothing in flight anywhere depends
// on such an envelope: what is in flight stays, and is never sent a second time for a refusal
// in another room.
State_roomChainsProtocolError :: proc(state: ^State, serverID: int, message: string) {
	// #76 M2: a refusal of a sealed edit names its message (common.messageRefusal).
	if messageID, base, named := messageRefusalParse(message); named {
		State_roomChainsEditRefused(state, serverID, messageID, base)
		return
	}
	staleKey := message == common.ROOM_KEY_OUT_OF_DATE_MESSAGE
	unknownDevice := message == common.ROOM_DEVICE_UNKNOWN_MESSAGE
	refused :=
		message == common.ROOM_KEY_ENVELOPE_INVALID_MESSAGE ||
		message == common.ROOM_LOG_NOT_ENCRYPTED_MESSAGE
	affected := make([dynamic]int, 0, 4, context.temp_allocator)
	nowMS := State_e2eeNowMS(state)
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			waited := room.keysFetching || room.distribution == .Sent
			// A fetch may be what was refused ("Not a room member").
			room.keysFetching = false
			// #285: they are sent again after a pause. One refusal more during the pause is
			// about the same try, and the two sentences handled below are answers.
			if waited &&
			   !staleKey &&
			   !unknownDevice &&
			   !refused &&
			   !E2EERetry_paused(room.setupRetry, nowMS) {
				E2EERetry_failed(&room.setupRetry, nowMS, rand.float64())
			}
			if room.distribution == .Sent {
				append(&affected, room.roomID)
			}
		}
	}
	for roomID in affected {
		room := State_findRoomChains(state, serverID, roomID)
		switch {
		case staleKey:
			// The epoch moved on: the queue goes on a new chain once the log says so.
			RoomChainRoom_dropSending(room)
			State_requestRoomLog(state, serverID, roomID)
		case unknownDevice:
			if RoomChainRoom_deviceRefused(room, room.sendingEpoch) {
				RoomChainRoom_dropSending(room)
				State_requestRoomLog(state, serverID, roomID)
			} else {
				why := State_roomChainsDeviceText(state, serverID, roomID)
				State_roomChainsRefuseQueue(state, serverID, roomID, why)
			}
		case refused:
			State_roomChainsRefuseQueue(state, serverID, roomID, message)
		}
	}
}

// Splits a refusal that names its message ("… (message N)", common.messageRefusal) into the
// message ID and the base sentence (borrowed).
messageRefusalParse :: proc(message: string) -> (messageID: int, base: string, ok: bool) {
	if !strings.has_suffix(message, ")") {
		return 0, "", false
	}
	open := strings.last_index(message, " (message ")
	if open < 0 {
		return 0, "", false
	}
	digits := message[open + len(" (message "):len(message) - 1]
	value, parsed := strconv.parse_int(digits, 10)
	if !parsed || value <= 0 {
		return 0, "", false
	}
	return value, message[:open], true
}

// The server refused a change of messageID (#76 M2). An edit of it in flight goes again first
// with a new chain when the room's key was out of date (the epoch moved on); any other refusal
// drops it, with the reason in the chat status (already set by the caller).
@(private = "file")
State_roomChainsEditRefused :: proc(state: ^State, serverID, messageID: int, base: string) {
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			for index := 0; index < len(room.inFlight); {
				entry := &room.inFlight[index]
				if entry.editMessageID != messageID {
					index += 1
					continue
				}
				if base == common.ROOM_KEY_OUT_OF_DATE_MESSAGE ||
				   (base == common.ROOM_DEVICE_UNKNOWN_MESSAGE &&
						   RoomChainRoom_deviceRefused(&room, entry.epoch)) {
					stale := entry.epoch
					inject_at(&room.queued, 0, entry.item)
					ordered_remove(&room.inFlight, index)
					// Unless messages refused before it already started a newer epoch's chain.
					if room.sendingEpoch == stale {
						RoomChainRoom_dropSending(&room)
					}
					roomID := room.roomID
					State_requestRoomLog(state, serverID, roomID)
					return
				}
				chainID := entry.chainID
				RoomChainQueued_deinit(&entry.item)
				ordered_remove(&room.inFlight, index)
				if roomChainRefusalDistrustsChain(base) {
					State_roomChainsDistrustChain(state, serverID, room.roomID, chainID)
				}
			}
		}
	}
}

// This computer has another device key now (State_becomeDevice). Readers take a chain only from the
// device that signed its envelope, so every room starts a new one.
State_roomChainsDeviceChanged :: proc(state: ^State) {
	for &chains in state.roomChains {
		for &room in chains.rooms {
			RoomChainRoom_dropSending(&room)
		}
	}
}

// Requests in flight died with the session: fetches and requests start over, a distribution
// that was never acknowledged takes its chain with it. Messages in flight may have been stored:
// they join the ones the history is searched for (sent_outcomes.odin), and an edit is dropped,
// for the next history page shows it. Queued messages stay queued.
State_roomChainsConnectionReset :: proc(state: ^State, serverID: int) {
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			room.keysFetching = false
			room.keysFetched = false
			// The next session fetches at once.
			room.historyLiveMS = 0
			room.historyWaitMS = 0
			room.historyFollowUp = false
			room.fetchResumeID = 0
			room.setupRetry = {}
			room.deviceRefusedAt = 0
			// The next session starts with this profile's bundle.
			room.ownKeyDueMS = 0
			clear(&room.requested)
			clear(&room.answered)
			for &entry in room.inFlight {
				if entry.editMessageID > 0 {
					continue
				}
				blobIDs := make(
					[]common.AttachmentBlobID,
					len(entry.attachments),
					context.temp_allocator,
				)
				for attachment, index in entry.attachments {
					blobIDs[index] = attachment.blobId
				}
				append(
					&state.sentMessages,
					SentMessage {
						serverID = serverID,
						roomID = room.roomID,
						clientMessageID = entry.clientMessageID,
						content = entry.content,
						files = State_sentFiles(state, serverID, blobIDs),
						newestKnownID = entry.newestKnownID,
					},
				)
				entry.content = ""
			}
			RoomChainRoom_clearInFlight(&room)
			if room.distribution == .Sent {
				RoomChainRoom_dropSending(&room)
			}
		}
	}
}

// Keys of users changed (fetched, pushed, trusted): distributions and answers that waited for
// them go on.
State_roomChainsKeysChanged :: proc(state: ^State, serverID: int) {
	rooms := make([dynamic]int, 0, 4, context.temp_allocator)
	for chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for room in chains.rooms {
			append(&rooms, room.roomID)
		}
	}
	for roomID in rooms {
		State_roomChainsRetryEnvelopes(state, serverID, roomID)
		State_roomChainsAnswerPending(state, serverID, roomID)
		State_roomChainsPump(state, serverID, roomID)
	}
}

// After Connected (the key store is loaded): queued messages go out once their chain is set up.
State_roomChainsConnected :: proc(state: ^State, serverID: int) {
	State_roomChainsKeysChanged(state, serverID)
}

// ── View ─────────────────────────────────────────────────────────

// The text a transcript shows for a room message, whether it is a placeholder, and its badge
// (static strings or allocator).
roomMessageDisplay :: proc(
	state: ^State,
	serverID: int,
	entry: RoomMessageEntry,
	allocator := context.temp_allocator,
) -> (
	text: string,
	placeholder: bool,
	badge: string,
) {
	// Protocol 30: a tombstone (D6) and the latest verified edit (message_edits.odin); the
	// "(edited)" marker is the view's (messageEditMarker).
	if entry.deleted {
		return messageDeletedText(entry.edit), true, ""
	}
	switch entry.security.protection {
	case .Plain:
		return messageEditCurrentText(entry.content, entry.edit), false, ""
	case .Encrypted:
		return messageEditCurrentText(entry.content, entry.edit), false, "🔒"
	case .Failed:
		return DIRECT_UNDECRYPTABLE_TEXT, true, ""
	case .Hidden:
		// Never drawn (roomMessageShown); nothing of it is shown if it were.
		return "", true, ""
	case .Pending:
		if len(entry.sealed) == 0 {
			return DIRECT_CHECKING_TEXT, true, ""
		}
		if entry.security.wait == .Key {
			header := entry.security.header
			chain := RoomChainRef{header.epoch, entry.senderId, header.chainID}
			if State_roomKeyNeverComes(
				state,
				serverID,
				entry.roomId,
				entry.senderId,
				header.epoch,
			) {
				return ROOM_BEFORE_DEVICE_TEXT, true, ""
			}
			if State_messageSyncLeftBehind(state, serverID, entry.roomId, chain) {
				return ROOM_KEY_NEVER_CAME_TEXT, true, ""
			}
			name := entry.senderNickname
			if len(name) == 0 {
				name = State_e2eeUserName(state, serverID, entry.senderId)
			}
			name = common.nameInText(name)
			return fmt.aprintf(ROOM_WAITING_FOR_KEY_FORMAT, name, allocator = allocator), true, ""
		}
		return DIRECT_OPENING_TEXT, true, ""
	}
	return entry.content, false, ""
}

// Unix seconds of a PostgreSQL timestamptz text (parseServerTimestampUS). Used to place member
// list changes among messages.
parseServerTimestampUnix :: proc(text: string) -> (seconds: i64, ok: bool) {
	microseconds := parseServerTimestampUS(text) or_return
	return math.floor_div(microseconds, 1_000_000), true
}

// Unix microseconds of a PostgreSQL timestamptz text ("2026-11-14 21:10:51.123456+00", with an
// optional ":MM" on the offset), or false, also when a field is out of its range: a 13th month
// is no time, not one in the next year.
parseServerTimestampUS :: proc(text: string) -> (microseconds: i64, ok: bool) {
	digits :: proc(text: string, start, count: int) -> (value: int, ok: bool) {
		if start + count > len(text) {
			return 0, false
		}
		for index in start ..< start + count {
			character := text[index]
			if character < '0' || character > '9' {
				return 0, false
			}
			value = value * 10 + int(character - '0')
		}
		return value, true
	}
	if len(text) < 19 || text[4] != '-' || text[7] != '-' || (text[10] != ' ' && text[10] != 'T') {
		return 0, false
	}
	year := digits(text, 0, 4) or_return
	month := digits(text, 5, 2) or_return
	day := digits(text, 8, 2) or_return
	hour := digits(text, 11, 2) or_return
	minute := digits(text, 14, 2) or_return
	second := digits(text, 17, 2) or_return
	if datetime.validate_year_month_day(year, month, day) != .None ||
	   datetime.validate_hour_minute_second(hour, minute, second, 0) != .None {
		return 0, false
	}
	position := 19
	fraction, unit := 0, 100_000
	if position < len(text) && text[position] == '.' {
		position += 1
		for position < len(text) && text[position] >= '0' && text[position] <= '9' {
			fraction += int(text[position] - '0') * unit
			unit /= 10
			position += 1
		}
	}
	offset := 0
	if position < len(text) {
		sign := text[position]
		if sign != '+' && sign != '-' {
			return 0, false
		}
		offsetHours := digits(text, position + 1, 2) or_return
		offsetMinutes := 0
		if position + 3 < len(text) && text[position + 3] == ':' {
			offsetMinutes = digits(text, position + 4, 2) or_return
		}
		if offsetHours > 15 || offsetMinutes > 59 {
			// PostgreSQL knows no offset of 16 hours or more.
			return 0, false
		}
		offset = (offsetHours * 60 + offsetMinutes) * 60
		if sign == '-' {
			offset = -offset
		}
	}
	// Days from the civil date (Howard Hinnant's algorithm).
	y := year
	if month <= 2 {
		y -= 1
	}
	era := (y >= 0 ? y : y - 399) / 400
	yearOfEra := y - era * 400
	shiftedMonth := month > 2 ? month - 3 : month + 9
	dayOfYear := (153 * shiftedMonth + 2) / 5 + day - 1
	dayOfEra := yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
	days := era * 146097 + dayOfEra - 719468
	seconds := days * 86400 + hour * 3600 + minute * 60 + second - offset
	return i64(seconds) * 1_000_000 + i64(fraction), true
}

// The text PostgreSQL would send for that time in UTC, as parseServerTimestampUS reads it. The
// caller frees it.
formatServerTimestampUS :: proc(microseconds: i64) -> string {
	seconds := math.floor_div(microseconds, 1_000_000)
	moment := time.unix(seconds, 0)
	year, month, day := time.date(moment)
	hour, minute, second := time.clock_from_time(moment)
	return fmt.aprintf(
		"%04d-%02d-%02d %02d:%02d:%02d.%06d+00",
		year,
		int(month),
		day,
		hour,
		minute,
		second,
		microseconds - seconds * 1_000_000,
	)
}

// A sealed message that failed before its signature was checked (log failed, sender not a
// member, index out of range): shown as "could not be decrypted" only when its signature
// verifies against the sender's identity (#90), otherwise not shown at all.
@(private = "file")
State_roomSettleSealed :: proc(
	state: ^State,
	serverID, roomID: int,
	keys: RoomChainKeys,
	entry: ^RoomMessageEntry,
	decoded: common.SealedRoomMessage,
	security: RoomMessageSecurity,
) {
	account, accountOK := State_senderDevices(state, serverID, roomID, entry.senderId).?
	signedBy: MessageSignedBy
	if keys.ready && accountOK {
		signedBy = messageSignedBy(account, entry.signer)
	}
	verified :=
		signedBy.verdict == .Check &&
		common.verifyRoomMessageSignature(
			decoded,
			common.RoomMessageContext {
				serverIdentityPublicKey = keys.serverIdentityPublicKey,
				roomID = roomID,
				senderUserID = entry.senderId,
				clientMessageID = entry.clientMessageId,
			},
			signedBy.key,
		) ==
			.None
	settled := security
	if !verified {
		settled.protection = .Hidden
		roomEntryHide(entry, settled)
		return
	}
	entry.security = settled
}
