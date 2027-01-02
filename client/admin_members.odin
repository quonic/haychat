package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// The Members table of Server settings → Admin (#70): which accounts it lists. The accounts are
// the server's whole user directory, which this client gets with ServerUserList, so the search,
// the filters and the pages are decided here and nothing is asked of the server.
//
// A search by name, a role and a banned state narrow the list, and ADMIN_MEMBERS_PAGE_SIZE of
// what is left are built into rows and drawn at a time, which keeps the sections below the table
// within reach. The filter and the page are state of the open screen
// (ServerSettingsForm.memberFilter), read against the directory every frame, so a live change (a
// rename, a role, a ban, a new account) moves accounts in and out of the list but never touches
// the filter.
//
// Every frame drawn while Server settings is open therefore filters and sorts the whole
// directory: about 0.4 ms for 2,000 accounts and 2 to 4 ms for 10,000 in a release build, over
// 10 ms for 10,000 in a debug one. The order is not kept from frame to frame, because presence,
// renames, roles, bans and new lists change the directory in many places, and one that forgot to
// drop the kept order would leave pointers to accounts that are gone.
//
// Rows move for that reason, and an admin's own change can move them too ("Remove admin" under
// the Admins filter). The accounts being acted on are therefore kept listed whatever the filter
// says: the one with the open confirmation, the one with the open role picker, the one with the
// open panel for a new account, and the last one an action was used on, until the filter or the
// page is changed. When the page does not hold a kept account it comes before the page's rows.
// Every control names its account by ID.

ADMIN_MEMBERS_PAGE_SIZE :: 20
ADMIN_MEMBERS_SEARCH_MAX_BYTES :: 64

AdminMemberStateFilter :: enum u8 {
	Any,
	Banned,
	NotBanned,
}

AdminMemberFilter :: struct {
	// Edited in place by the search box.
	search:      [dynamic]u8,
	// A role's ID, or 0 for every account. The built-in role means the admins.
	roleID:      int,
	banned:      AdminMemberStateFilter,
	// From 0. The view clamps it, since the list may shrink under it.
	page:        int,
	// The account an action was last used on (0 for none).
	actedUserID: int,
	// Another page was asked for: the view scrolls up to its first row, since the lower pager
	// may have been used.
	scrollToTop: bool,
}

AdminMemberFilter_deinit :: proc(filter: ^AdminMemberFilter) {
	delete(filter.search)
	filter^ = {}
}

AdminMemberFilter_reset :: proc(filter: ^AdminMemberFilter) {
	clear(&filter.search)
	filter.roleID = 0
	filter.banned = .Any
	AdminMemberFilter_changed(filter)
}

// The first page again, without the account acted on last: what the admin asked to see changed.
@(private = "file")
AdminMemberFilter_changed :: proc(filter: ^AdminMemberFilter) {
	filter.page = 0
	filter.actedUserID = 0
	filter.scrollToTop = false
}

// ── Actions ───────────────────────────────────────────────────────

// The search box's text changed (it edits form.memberFilter.search in place).
State_adminMemberSearchChanged :: proc(state: ^State) {
	AdminMemberFilter_changed(&state.serverSettings.memberFilter)
}

// Lists only the holders of roleID (0 for everyone).
State_setAdminMemberRoleFilter :: proc(state: ^State, roleID: int) {
	filter := &state.serverSettings.memberFilter
	filter.roleID = roleID
	AdminMemberFilter_changed(filter)
}

State_setAdminMemberStateFilter :: proc(state: ^State, banned: AdminMemberStateFilter) {
	filter := &state.serverSettings.memberFilter
	filter.banned = banned
	AdminMemberFilter_changed(filter)
}

State_clearAdminMemberFilter :: proc(state: ^State) {
	AdminMemberFilter_reset(&state.serverSettings.memberFilter)
}

State_setAdminMemberPage :: proc(state: ^State, page: int) {
	filter := &state.serverSettings.memberFilter
	filter.page = max(0, page)
	filter.actedUserID = 0
	filter.scrollToTop = true
}

// An action was used on userID: its row stays listed (see the top of this file).
State_noteAdminMemberActed :: proc(state: ^State, serverID, userID: int) {
	form := &state.serverSettings
	if form.open && form.serverID == serverID {
		form.memberFilter.actedUserID = userID
	}
}

// ── The list ──────────────────────────────────────────────────────

// By name (as memberLess orders equal online states), then by ID: unlike the sidebar, the
// Members table does not put online accounts first, so its rows do not move under the pointer.
@(private = "file")
adminMemberLess :: proc(a, b: ^common.UserSummary) -> bool {
	return memberNameLess(a^, b^)
}

// Whether user passes the filter. search is trimmed; the name is compared as the table shows
// it ("User 7" for an account without one), ASCII letters in either case and every other
// character exactly, as names are sorted everywhere in the client (lessFolded).
@(private = "file")
adminMemberMatches :: proc(
	user: ^common.UserSummary,
	search: string,
	role: ^common.RoleSummary,
	banned: AdminMemberStateFilter,
) -> bool {
	switch banned {
	case .Any:
	case .Banned:
		if !user.isBanned {
			return false
		}
	case .NotBanned:
		if user.isBanned {
			return false
		}
	}
	if role != nil {
		holds := role.builtin ? user.isAdmin : slice.contains(user.roleIds[:], role.id)
		if !holds {
			return false
		}
	}
	return len(search) == 0 || containsFolded(userLabel(user.nickname, user.id), search)
}

// Where a list cut into pages stands: its pager, drawn by viewAdminPager.
AdminPagerView :: struct {
	page:      int, // From 0
	pageCount: int, // At least 1
	pageLabel: string, // "Page 2 of 5"
}

// The pager for count rows, pageSize at a time, and the rows [first, last) of the page: the one
// asked for, or the last one when the list has shrunk under it.
buildAdminPager :: proc(
	page, count, pageSize: int,
	allocator := context.temp_allocator,
) -> (
	pager: AdminPagerView,
	first, last: int,
) {
	pager.pageCount = max(1, (count + pageSize - 1) / pageSize)
	pager.page = clamp(page, 0, pager.pageCount - 1)
	pager.pageLabel = fmt.aprintf(
		"Page %d of %d",
		pager.page + 1,
		pager.pageCount,
		allocator = allocator,
	)
	first = pager.page * pageSize
	last = min(first + pageSize, count)
	return
}

// One page of the filtered accounts.
AdminMemberPage :: struct {
	users:       []^common.UserSummary, // Borrowed from the directory, in the view allocator
	matches:     int, // How many accounts pass the filter, on every page
	using pager: AdminPagerView,
}

// The accounts of users that pass the filter, by name, and those of keptUserIDs whether they
// pass it or not, cut to one page (clamped to the last). A kept account that is not on the page
// comes before its rows. role is the filter's (nil for any).
buildAdminMemberPage :: proc(
	users: []common.UserSummary,
	filter: AdminMemberFilter,
	role: ^common.RoleSummary,
	keptUserIDs: []int,
	allocator := context.temp_allocator,
) -> (
	result: AdminMemberPage,
) {
	search := strings.trim_space(string(filter.search[:]))
	listed := make([dynamic]^common.UserSummary, 0, allocator)
	kept := make([dynamic]^common.UserSummary, 0, len(keptUserIDs), allocator)
	for &user in users {
		matches := adminMemberMatches(&user, search, role, filter.banned)
		if matches {
			result.matches += 1
		}
		isKept := slice.contains(keptUserIDs, user.id)
		if isKept {
			append(&kept, &user)
		}
		if matches || isKept {
			append(&listed, &user)
		}
	}
	slice.sort_by(listed[:], adminMemberLess)
	first, last: int
	result.pager, first, last = buildAdminPager(
		filter.page,
		len(listed),
		ADMIN_MEMBERS_PAGE_SIZE,
		allocator,
	)
	page := listed[first:last]
	shown := make([dynamic]^common.UserSummary, 0, len(page) + len(kept), allocator)
	for user in kept {
		if !slice.contains(page, user) {
			append(&shown, user)
		}
	}
	append(&shown, ..page)
	result.users = shown[:]
	return
}

// ── View model ────────────────────────────────────────────────────

// What the Members table shows above and below its rows.
AdminMembersView :: struct {
	roleChoices:  []AdminInviteChoice, // id is the role ID, 0 for any
	stateChoices: []AdminInviteChoice, // id is the AdminMemberStateFilter
	filtered:     bool, // A search or filter is set: offer to clear it
	countLabel:   string, // "3 of 40 accounts"
	bansCutNote:  string, // Not every ban's details are loaded (#303), or ""
	using pager:  AdminPagerView,
	// Why there are no rows, or "".
	emptyNote:    string,
}

// The filter, the count and the page of the Members table, and the accounts on it. Strings are
// in allocator or borrowed from State.
buildAdminMembersView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: AdminMembersView,
	users: []^common.UserSummary,
) {
	// The filter belongs to the open screen; without it this is the first page of everyone.
	form := &state.serverSettings
	filter: AdminMemberFilter
	kept := make([dynamic]int, 0, 4, allocator)
	if form.open && form.serverID == serverID {
		filter = form.memberFilter
		for userID in ([?]int {
				form.adminConfirm.kind != .None ? form.adminConfirm.userID : 0,
				form.memberRolesUserID,
				form.newAccount.oldUserID,
				filter.actedUserID,
			}) {
			if userID > 0 && !slice.contains(kept[:], userID) {
				append(&kept, userID)
			}
		}
	}

	// A role that was deleted filters nothing.
	role := State_findRole(state, serverID, filter.roleID)
	selectedRoleID := role != nil ? role.id : 0
	roleChoices := make([dynamic]AdminInviteChoice, 0, allocator)
	append(
		&roleChoices,
		AdminInviteChoice{label = "Any role", checked = selectedRoleID == 0, enabled = true},
	)
	for known in State_roles(state, serverID) {
		append(
			&roleChoices,
			AdminInviteChoice {
				id = known.id,
				label = known.builtin ? "Admins" : known.name,
				checked = selectedRoleID == known.id,
				enabled = true,
			},
		)
	}
	view.roleChoices = roleChoices[:]
	stateChoices := make([]AdminInviteChoice, len(AdminMemberStateFilter), allocator)
	for choice, index in AdminMemberStateFilter {
		stateChoices[index] = {
			id      = int(choice),
			label   = adminMemberStateFilterLabel(choice),
			checked = filter.banned == choice,
			enabled = true,
		}
	}
	view.stateChoices = stateChoices
	view.filtered = len(filter.search) > 0 || selectedRoleID != 0 || filter.banned != .Any

	directory: []common.UserSummary
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		directory = state.serverDirectCaches[index].users[:]
	}
	page := buildAdminMemberPage(directory, filter, role, kept[:], allocator)
	view.pager = page.pager
	view.countLabel = fmt.aprintf(
		"%d of %d %s",
		page.matches,
		len(directory),
		len(directory) == 1 ? "account" : "accounts",
		allocator = allocator,
	)
	view.bansCutNote = adminBansCutNote(state, serverID, allocator)
	switch {
	case len(directory) == 0:
		view.emptyNote = "The member list has not arrived yet."
	case len(page.users) == 0:
		view.emptyNote = "No account matches."
	}
	return view, page.users
}

adminMemberStateFilterLabel :: proc(banned: AdminMemberStateFilter) -> string {
	switch banned {
	case .Any:
		return "Any state"
	case .Banned:
		return "Only banned"
	case .NotBanned:
		return "Not banned"
	}
	return ""
}
