package common

import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// The moderation log and the bans (moderation.odin, protocol 47, #113).

@(test)
testModerationActionsArePinned :: proc(t: ^testing.T) {
	_ = t
	pinned := [ModerationAction]int {
		.Unknown     = 0,
		.GrantAdmin  = 1,
		.RevokeAdmin = 2,
		.Rename      = 3,
		.Kick        = 4,
		.Ban         = 5,
		.Unban       = 6,
		.Restrict    = 7,
		.Unrestrict  = 8,
		.CreateRole  = 9,
		.EditRole    = 10,
		.DeleteRole  = 11,
		.MoveRole    = 12,
		.SetRoles    = 13,
		.InviteRoles = 14,
		.StopVideo   = 15,
		.ReplaceAccount = 16,
	}
	for value, action in pinned {
		assert(
			int(action) == value,
			fmt.tprintf("expected %v to stay %d, got %d", action, value, int(action)),
		)
	}
}

@(test)
testModerationPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	{
		encoded, err := cbor.marshal(ClientAdminMoveRolePayload{roleId = 4, belowRoleId = 7})
		assert(err == nil, "expected ClientAdminMoveRolePayload to encode")
		defer delete(encoded)
		decoded: ClientAdminMoveRolePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		assert(
			decoded == ClientAdminMoveRolePayload{roleId = 4, belowRoleId = 7},
			fmt.tprintf("expected role 4 below role 7, got %v", decoded),
		)
	}
	{
		page := ServerAdminModerationLogPayload {
			beforeId = 40,
			filter   = {targetUserId = 9, actorUserId = 3},
			hasMore  = true,
		}
		page.entries = make([dynamic]ModerationLogEntry, context.temp_allocator)
		append(
			&page.entries,
			ModerationLogEntry {
				id = 39,
				action = .Ban,
				createdAt = "2026-12-24 10:00:00+00",
				actorUserId = 3,
				actorName = "mod",
				targetUserId = 9,
				targetName = "mallory",
				reason = "spam",
				roomsFailed = "vault, den",
			},
			ModerationLogEntry {
				id = 38,
				action = .EditRole,
				createdAt = "2026-12-24 09:00:00+00",
				roleId = 5,
				roleName = "helpers",
				newName = "hosts",
				permissionsBefore = {.CreateInvites},
				permissionsAfter = {.CreateInvites, .KickMembers},
			},
		)
		encoded, err := cbor.marshal(page)
		assert(err == nil, "expected ServerAdminModerationLogPayload to encode")
		defer delete(encoded)
		decoded: ServerAdminModerationLogPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the page to decode")
		defer ServerAdminModerationLogPayload_deinit(&decoded)
		assert(
			decoded.beforeId == 40 &&
			decoded.filter == page.filter &&
			decoded.hasMore &&
			len(decoded.entries) == 2,
			fmt.tprintf("expected two entries before 40, got %v", decoded),
		)
		assert(
			decoded.entries[0].action == .Ban &&
			decoded.entries[0].actorName == "mod" &&
			decoded.entries[0].targetName == "mallory" &&
			decoded.entries[0].reason == "spam" &&
			decoded.entries[0].roomsFailed == "vault, den",
			fmt.tprintf("expected mod's ban of mallory, got %v", decoded.entries[0]),
		)
		assert(
			decoded.entries[1].newName == "hosts" &&
			decoded.entries[1].permissionsBefore == {.CreateInvites} &&
			decoded.entries[1].permissionsAfter == {.CreateInvites, .KickMembers},
			fmt.tprintf("expected the role's edit, got %v", decoded.entries[1]),
		)
		for entry in decoded.entries {
			assert(moderationLogEntryIsValid(entry), "expected the entries to be valid")
		}
		assert(!moderationLogEntryIsValid({}), "expected an entry without an ID to be refused")
	}
	{
		bans := make([dynamic]AdminBan, context.temp_allocator)
		append(
			&bans,
			AdminBan {
				userId = 9,
				reason = "spam",
				bannedAt = "2026-12-24 10:00:00+00",
				bannedByUserId = 3,
				bannedByName = "mod",
			},
		)
		encoded, err := cbor.marshal(
			ServerAdminBansPayload{beforeId = 12, bans = bans, hasMore = true},
		)
		assert(err == nil, "expected ServerAdminBansPayload to encode")
		defer delete(encoded)
		decoded: ServerAdminBansPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the bans to decode")
		defer ServerAdminBansPayload_deinit(&decoded)
		assert(
			decoded.beforeId == 12 &&
			decoded.hasMore &&
			len(decoded.bans) == 1 &&
			decoded.bans[0] == bans[0] &&
			adminBanIsValid(decoded.bans[0]),
			fmt.tprintf("expected mallory's ban, got %v", decoded.bans),
		)
	}
	{
		request := ClientAdminListModerationLogPayload {
			beforeId = 40,
			filter   = {actorUserId = 3},
		}
		encoded, err := cbor.marshal(request)
		assert(err == nil, "expected ClientAdminListModerationLogPayload to encode")
		defer delete(encoded)
		decoded: ClientAdminListModerationLogPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil && decoded == request,
			fmt.tprintf("expected %v, got %v", request, decoded),
		)
	}
	{
		encoded, err := cbor.marshal(ClientAdminListBansPayload{beforeId = 12})
		assert(err == nil, "expected ClientAdminListBansPayload to encode")
		defer delete(encoded)
		decoded: ClientAdminListBansPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil && decoded.beforeId == 12,
			fmt.tprintf("expected the bans before account 12, got %v", decoded),
		)
	}
}

@(test)
testModerationLogFilters :: proc(t: ^testing.T) {
	_ = t
	ban := ModerationLogEntry{actorUserId = 3, targetUserId = 9}
	byOperator := ModerationLogEntry{targetUserId = 9}
	role := ModerationLogEntry{actorUserId = 3, roleId = 5}
	Case :: struct {
		filter:                ModerationLogFilter,
		ban, byOperator, role: bool,
	}
	for testCase in ([?]Case {
			{{}, true, true, true},
			{{targetUserId = 9}, true, true, false},
			{{actorUserId = 3}, true, false, true},
			{{targetUserId = 9, actorUserId = 3}, true, false, false},
			{{targetUserId = 3}, false, false, false},
			{{actorUserId = 9}, false, false, false},
		}) {
		assert(
			moderationLogFilterMatches(testCase.filter, ban) == testCase.ban &&
			moderationLogFilterMatches(testCase.filter, byOperator) == testCase.byOperator &&
			moderationLogFilterMatches(testCase.filter, role) == testCase.role,
			fmt.tprintf("expected %v", testCase),
		)
		assert(moderationLogFilterIsValid(testCase.filter), "expected the filter to be valid")
	}
	for filter in ([?]ModerationLogFilter{{targetUserId = -1}, {actorUserId = -1}}) {
		assert(!moderationLogFilterIsValid(filter), fmt.tprintf("expected %v refused", filter))
	}
}

@(test)
testAdminReasons :: proc(t: ^testing.T) {
	_ = t
	longest := strings.repeat("r", ADMIN_REASON_MAX_BYTES, context.temp_allocator)
	tooLong := strings.repeat("r", ADMIN_REASON_MAX_BYTES + 1, context.temp_allocator)
	for reason in ([]string{"", "spam", " spaces ", "Grüße 👋", longest}) {
		assert(adminReasonIsValid(reason), fmt.tprintf("expected %q to be a valid reason", reason))
	}
	for reason in ([]string{tooLong, "two\nlines", "tab\there", "\x00", "\u0085", "\xff\xfe"}) {
		assert(!adminReasonIsValid(reason), fmt.tprintf("expected %q to be refused", reason))
	}

	Normalized :: struct {
		reason, expected: string,
	}
	cases := [?]Normalized {
		{"spam", "spam"},
		{"  spam links  ", "spam links"},
		{"\u2003spam\u00a0", "spam"},
		{"", ""},
		{"   ", ""},
		{"\u00a0\u2003\u3000", ""},
		// Nothing to see: zero-width space, word joiner, byte order mark, Hangul filler,
		// braille blank, a tag character.
		{"\u200b", ""},
		{" \u2060 \ufeff ", ""},
		{"\u3164", ""},
		{"\u2800\u2800", ""},
		{"\U000e0041", ""},
		// Something to see, whatever is around it.
		{"👩‍👩‍👧", "👩‍👩‍👧"},
		{".", "."},
	}
	for entry in cases {
		got := reasonNormalized(entry.reason)
		assert(
			got == entry.expected,
			fmt.tprintf("expected %q to be kept as %q, got %q", entry.reason, entry.expected, got),
		)
	}
}
