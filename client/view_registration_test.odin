package client

import "core:testing"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"
import "ui"

// Admin → Invites as it is drawn, clicked with the mouse. The clock is the test's.

@(private = "file")
InvitesViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    State,
	view:     RegistrationAdminView,
	clicked:  RegistrationAdminAction, // what the last frame returned
}

@(private = "file")
InvitesViewTest_frame :: proc(test: ^InvitesViewTest) {
	ui.beginFrame(&test.ctx)
	column := ui.Rect{20, 20, 700, 700}
	test.clicked = viewRegistrationAdmin(&test.state, &test.ctx, &column, test.view, 1)
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

// Clicks at p and returns what the view made of it.
@(private = "file")
InvitesViewTest_click :: proc(test: ^InvitesViewTest, p: ui.Vec2) -> RegistrationAdminAction {
	action: RegistrationAdminAction
	for down in ([]bool{true, false}) {
		event: SDL.Event
		event.button = SDL.MouseButtonEvent {
			type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
			button = SDL.BUTTON_LEFT,
			down   = down,
			clicks = 1,
			x      = p.x,
			y      = p.y,
		}
		test.ctx.input.mouseInWindow = true
		_ = ui.handleEvent(&test.ctx, &event)
		InvitesViewTest_frame(test)
		if test.clicked.kind != .None {
			action = test.clicked
		}
	}
	return action
}

// #311: a code that another admin makes, or one that somebody uses up, moves the list under the
// pointer. The Revoke that comes to lie there takes no click for a moment.
@(test)
testInvitesHoldRevokeBackWhenTheListMoves :: proc(t: ^testing.T) {
	test: InvitesViewTest
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	test.surface = SDL.CreateSurface(760, 740, .RGBA32)
	defer SDL.DestroySurface(test.surface)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	defer SDL.DestroyRenderer(test.renderer)
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	defer ui.destroy(&test.ctx)
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)

	mine := AdminInviteRow{inviteID = 7, label = "for bob", detail = "1 use", canRevoke = true}
	theirs := AdminInviteRow{inviteID = 8, label = "for carol", detail = "1 use", canRevoke = true}
	test.view.showInvites = true
	test.view.invitesLoaded = true
	test.view.invites = {mine}
	InvitesViewTest_frame(&test)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	InvitesViewTest_frame(&test)
	drawn, found := ui.Automation_findWidget(
		test.ctx.automation,
		ui.idOf("admin-invite-revoke", 1, 7),
	)
	assert(found, "expected Revoke in view")
	p := ui.rectCentre(drawn)
	action := InvitesViewTest_click(&test, p)
	testing.expectf(
		t,
		action.kind == .Revoke && action.id == 7,
		"expected a list at rest to take the click, got %v",
		action,
	)

	test.view.invites = {theirs, mine}
	InvitesViewTest_frame(&test)
	action = InvitesViewTest_click(&test, p)
	testing.expectf(t, action.kind == .None, "expected the click held back, got %v", action)
	// The click that was ignored starts the time again.
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	action = InvitesViewTest_click(&test, p)
	testing.expectf(
		t,
		action.kind == .Revoke && action.id == 8,
		"expected Revoke to work after a moment, got %v",
		action,
	)
}
