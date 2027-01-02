package common

import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// A new account in the place of an old one (replace_account.odin, protocol 62, #467).

@(test)
testReplaceAccountPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	{
		request := ClientAdminReplaceAccountPayload {
			oldUserId = 4,
			newUserId = 9,
			confirmed = true,
		}
		encoded, err := cbor.marshal(request)
		defer delete(encoded)
		decoded: ClientAdminReplaceAccountPayload
		assert(
			err == nil && cbor.unmarshal(encoded, &decoded) == nil && decoded == request,
			fmt.tprintf("expected %v, got %v", request, decoded),
		)
	}
	{
		answer := ServerAdminReplacedAccountPayload {
			oldUserId = 4,
			newUserId = 9,
			confirmed = true,
			name = strings.clone("bob"),
			oldName = strings.clone("bob (old)"),
			roleIds = slice.clone_to_dynamic([]int{2, 3}),
			becomesAdmin = true,
			isRestricted = true,
			restrictedChanged = true,
			roomsAdded = 5,
			wasBanned = true,
			inviteCodes = 2,
			failedRoomIds = slice.clone_to_dynamic([]int{8}),
		}
		append(
			&answer.encryptedRooms,
			AdminReplacedAccountRoom {
				roomId = 8,
				name = strings.clone("vault"),
				managerIds = slice.clone_to_dynamic([]int{1, 6}),
				membersCanAdd = true,
				youCanAdd = true,
			},
		)
		defer ServerAdminReplacedAccountPayload_deinit(&answer)
		encoded, err := cbor.marshal(answer)
		defer delete(encoded)
		decoded: ServerAdminReplacedAccountPayload
		assert(err == nil && cbor.unmarshal(encoded, &decoded) == nil, "expected the answer")
		defer ServerAdminReplacedAccountPayload_deinit(&decoded)
		assert(
			fmt.tprint(decoded) == fmt.tprint(answer),
			fmt.tprintf("expected %v, got %v", answer, decoded),
		)
	}
	{
		list: ServerAdminNewAccountsPayload
		append(
			&list.accounts,
			AdminNewAccount{userId = 9, createdAt = strings.clone("2027-01-02 10:00:00+00")},
		)
		defer AdminNewAccounts_deinit(&list.accounts)
		encoded, err := cbor.marshal(list)
		defer delete(encoded)
		decoded: ServerAdminNewAccountsPayload
		assert(err == nil && cbor.unmarshal(encoded, &decoded) == nil, "expected the list")
		defer AdminNewAccounts_deinit(&decoded.accounts)
		assert(
			fmt.tprint(decoded) == fmt.tprint(list),
			fmt.tprintf("expected %v, got %v", list, decoded),
		)
	}
}

// One entry is about two accounts, and the filter by account finds it from either.
@(test)
testReplacedAccountsAreFoundFromEither :: proc(t: ^testing.T) {
	_ = t
	entry := ModerationLogEntry {
		action       = .ReplaceAccount,
		actorUserId  = 1,
		targetUserId = 4,
		newUserId    = 9,
	}
	for userID in ([]int{0, 4, 9}) {
		assert(
			moderationLogFilterMatches({targetUserId = userID}, entry),
			fmt.tprintf("expected the entry for account %d", userID),
		)
	}
	assert(
		!moderationLogFilterMatches({targetUserId = 1}, entry) &&
		!moderationLogFilterMatches({targetUserId = 9, actorUserId = 2}, entry),
		"expected the entry for nobody else",
	)
}
