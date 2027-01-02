package client

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "hotkey"
import "motion"
import "systemfont"
import "ui"
import SDL "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

FONT_REGULAR :: #load("assets/fonts/InterVariable.ttf")
FONT_BOLD :: #load("assets/fonts/Inter-Bold.ttf")
FONT_ITALIC :: #load("assets/fonts/Inter-Italic.ttf")
FONT_EMOJI :: #load("assets/fonts/Twemoji-Mozilla.ttf")

WINDOW_DEFAULT_WIDTH :: 1280
WINDOW_DEFAULT_HEIGHT :: 800
WINDOW_MIN_WIDTH :: 800
WINDOW_MIN_HEIGHT :: 480
// Longest the loop sleeps without input, network events, or a UI deadline.
IDLE_MAX_WAIT_MS :: 1000
// Used only when SDL cannot register the wake event, so network events are still picked up.
WAKE_FALLBACK_POLL_MS :: 50

// Lets the network worker wake the UI loop. pending coalesces wakes, so a burst of network
// events pushes a single SDL event.
AppWake :: struct {
	eventType: u32,
	pending:   bool,
}

// Runs on the network worker thread. SDL_PushEvent is thread safe.
appWakeFromWorker :: proc(userdata: rawptr) {
	wake := (^AppWake)(userdata)
	if sync.atomic_exchange(&wake.pending, true) {
		return
	}
	event: SDL.Event
	event.type = SDL.EventType(wake.eventType)
	_ = SDL.PushEvent(&event)
}

main :: proc() {
	// The headless harness (headless.odin) never initialises SDL.
	if headlessRequested(os.args[1:]) {
		os.exit(headlessMain(os.args[1:]))
	}
	// A hidden debug mode (voice_loopback.odin): microphone → Opus → speakers, no window.
	if voiceLoopbackRequested(os.args[1:]) {
		os.exit(voiceLoopbackMain(os.args[1:]))
	}
	// A screen capture diagnostic (video_screen_check.odin): no window, no server.
	if videoScreenCheckRequested(os.args[1:]) {
		os.exit(videoScreenCheckMain(os.args[1:]))
	}
	// Any video source's capture check (video_capture_check.odin): no window, no server.
	if videoCaptureCheckRequested(os.args[1:]) {
		os.exit(videoCaptureCheckMain(os.args[1:]))
	}
	// Shows what the picture decoder makes of files (picture_check.odin): no window, no server.
	if pictureCheckRequested(os.args[1:]) {
		os.exit(pictureCheckMain(os.args[1:]))
	}
	// Lists cameras and grabs frames from one (video_camera_probe.odin), no window.
	if cameraProbeRequested(os.args[1:]) {
		os.exit(cameraProbeMain(os.args[1:]))
	}
	// UI script mode (ui_script.odin) drives this same window from a script.
	if uiScriptRequested(os.args[1:]) {
		os.exit(uiScriptMain(os.args[1:]))
	}
	// Registers this executable as the haychat:// handler for this user (#110), then exits.
	if schemeRegistrationRequested(os.args[1:]) {
		os.exit(registerSchemeHandler() ? 0 : 1)
	}
	// A haychat:// link (plan D19) goes to a HayChat window that already runs, if any.
	link := schemeLinkArgument(os.args[1:])
	if len(link) > 0 {
		initConfigHome()
		if schemeHandler(link) {
			os.exit(0)
		}
	}
	// One client per profile (#81, profile_lock.odin), taken only after a link hand-off above,
	// which reads and writes neither config.json nor the key store.
	#partial switch result := profileLockTakeForProcess(reportHeld = false); result {
	case .InUse, .NotAllowed:
		err := profileLockError(result)
		appShowConfigError(err)
		ConfigError_deinit(&err)
		os.exit(1)
	case .AlreadyRunning:
		// #168: a plain start only wants the window that is already there (window_raise.odin).
		if len(link) == 0 && windowRaiseRunning() {
			os.exit(0)
		}
		profileLockReportHeld()
		appShowProfileLockedError()
		os.exit(1)
	}
	if !runApp({registerURLHandler = true}) {
		os.exit(1)
	}
}

// The GUI's answer to a profile another client holds and no window to bring to the front: a
// message box (SDL shows one without SDL_Init, and without a window), next to
// profileLockReportHeld's stderr line.
@(private = "file")
appShowProfileLockedError :: proc() {
	message :: PROFILE_LOCK_HELD_MESSAGE +
		". Close the other HayChat window (or the headless client using this profile) first."
	_ = SDL.ShowSimpleMessageBox({.ERROR}, "HayChat", message, nil)
}

// The GUI's answer to a config.json it cannot read all of (#298), next to loadConfig's stderr line.
@(private = "file")
appShowConfigError :: proc(err: ConfigError) {
	message := strings.clone_to_cstring(ConfigError_dialogText(err), context.temp_allocator)
	flags: SDL.MessageBoxFlags = {.INFORMATION} if err.kind == .Deleted else {.ERROR}
	_ = SDL.ShowSimpleMessageBox(flags, "HayChat", message, nil)
}

AppOptions :: struct {
	// Set by --ui-script: the loop runs one script step per iteration and ends with the script.
	script:       ^UIScriptRunner,
	windowWidth:  i32, // 0 means WINDOW_DEFAULT_WIDTH
	windowHeight: i32, // 0 means WINDOW_DEFAULT_HEIGHT
	// Set only by main's GUI start (#169): register this executable as the haychat:// handler
	// when it is not already and config.json's register_url_handler allows it.
	registerURLHandler: bool,
}

runApp :: proc(options: AppOptions = {}) -> bool {
	// Before there is a window: with a config that cannot be read there will be none.
	config, configErr := loadConfig()
	defer Config_deinit(&config)
	defer ConfigError_deinit(&configErr)
	if configErr.kind != .None {
		if options.script == nil {
			appShowConfigError(configErr)
		}
		return false
	}

	_ = SDL.SetAppMetadata("HayChat", nil, "chat.haychat.client")
	// The text input draws IME composition itself.
	_ = SDL.SetHint(SDL.HINT_IME_IMPLEMENTED_UI, "composition")
	_ = SDL.SetHint(SDL.HINT_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR, "0")

	if !SDL.Init({.VIDEO, .EVENTS}) {
		fmt.eprintln("[Error] Failed to initialize SDL:", SDL.GetError())
		return false
	}
	defer SDL.Quit()
	// The camera subsystem starts only when something uses a camera (video_camera.odin).
	defer videoCameraShutdown()
	if !ttf.Init() {
		fmt.eprintln("[Error] Failed to initialize SDL_ttf:", SDL.GetError())
		return false
	}
	defer ttf.Quit()

	window := SDL.CreateWindow(
		"HayChat",
		options.windowWidth > 0 ? options.windowWidth : WINDOW_DEFAULT_WIDTH,
		options.windowHeight > 0 ? options.windowHeight : WINDOW_DEFAULT_HEIGHT,
		{.RESIZABLE, .HIGH_PIXEL_DENSITY},
	)
	if window == nil {
		fmt.eprintln("[Error] Failed to create the window:", SDL.GetError())
		return false
	}
	defer SDL.DestroyWindow(window)
	_ = SDL.SetWindowMinimumSize(window, WINDOW_MIN_WIDTH, WINDOW_MIN_HEIGHT)

	renderer := SDL.CreateRenderer(window, nil)
	if renderer == nil {
		fmt.eprintln("[Error] Failed to create the renderer:", SDL.GetError())
		return false
	}
	defer SDL.DestroyRenderer(renderer)
	_ = SDL.SetRenderVSync(renderer, 1)
	_ = SDL.SetRenderDrawBlendMode(renderer, {.BLEND})

	ctx: ui.Context
	if !ui.init(&ctx, window, renderer, {FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}) {
		return false
	}
	defer ui.destroy(&ctx)
	script := options.script
	if script != nil {
		ui.enableAutomation(&ctx)
		fmt.eprintln(
			"[Info] UI script: video driver",
			SDL.GetCurrentVideoDriver(),
			"renderer",
			SDL.GetRendererName(renderer),
		)
	}

	wake := AppWake {
		eventType = SDL.RegisterEvents(1),
	}
	wakeProc: NetworkWorkerEventQueuedProc = appWakeFromWorker
	if wake.eventType == 0 {
		fmt.eprintln("[Warning] No SDL user event available; polling for network events")
		wakeProc = nil
	}

	// The system's fonts, for characters that the embedded ones do not have (#309).
	ui.enableSystemFonts(&ctx, systemfont.systemFinder(), wakeProc, &wake)

	// init returns at once: the network worker connects in the background and the first frame
	// shows the connection status (or the first-run screen).
	state := init(config, wakeProc, &wake)
	Config_deinit(&config) // the state has its own copy
	// Deferred last so it runs first: the worker stops before the window and SDL go away.
	defer State_deinit(&state)
	// The haychat:// handler (#169), on its own thread; joined at exit, before State_deinit.
	urlHandlerWorker: ^thread.Thread
	if options.registerURLHandler && Config_registerURLHandler(state.config) {
		urlHandlerWorker = schemeStartupRegistrationStart()
	}
	defer schemeStartupRegistrationStop(urlHandlerWorker)
	// Another start on this profile asks this window to come to the front (#168). A scripted
	// window stays where it is.
	raiseWatch: WindowRaiseWatch
	if script == nil {
		WindowRaiseWatch_init(&raiseWatch)
	}
	defer WindowRaiseWatch_deinit(&raiseWatch)
	raises: WindowRaises
	// A conversation counts as viewed, and is marked read, only while the window has focus.
	// A UI script drives the window like a user sitting at it, so it counts as focused even
	// where the video driver (offscreen) never reports focus.
	state.windowFocused = script != nil || .INPUT_FOCUS in SDL.GetWindowFlags(window)
	// Global push-to-talk (issue 45). It wakes the loop like the network worker does. A UI
	// script gets none, so automation never reads the real keyboard.
	globalBackend := script != nil ? hotkey.Backend.None : hotkey.defaultBackend()
	globalWake: hotkey.ChangeProc = nil
	if wakeProc != nil {
		globalWake = appWakeFromWorker
	}
	state.voice.globalPushToTalk = hotkey.create(globalBackend, globalWake, &wake)
	// Attachments (F4): the native file dialogs answer on SDL's thread and wake the loop like
	// the network worker; a script answers them itself (attach-file, save-path).
	dialogs := State_fileDialogs(&state)
	dialogs.wake = wakeProc
	dialogs.wakeData = &wake
	if script != nil {
		script.dialogs = dialogs
	}
	// Video (#208): the frame store wakes the loop through its own SDL event (coalesced by the
	// store), set before any writer opens, so before voice is joined. The window draws streams
	// through its texture cache, freed before the renderer.
	videoWake: VideoSDLWake
	if VideoSDLWake_init(&videoWake) {
		VideoFrameStore_setWake(State_videoStore(&state), videoSDLWakePush, &videoWake)
	} else {
		fmt.eprintln("[Warning] No SDL user event for video; video redraws with other events")
	}
	videoCache: VideoTextureCache
	VideoTextureCache_init(&videoCache, renderer, State_videoStore(&state))
	State_videoAddCache(&state, &videoCache)
	defer {
		State_videoRemoveCache(&state, &videoCache)
		VideoTextureCache_destroy(&videoCache)
	}
	// Pictures (#142): the transcript draws them from textures, freed before the renderer. The
	// decoder is checked now, so that messages know whether to keep the space for them.
	State_usePictureSurfaces(&state, pictureTextures(renderer))
	defer State_usePictureSurfaces(&state, {})
	_ = State_pictureDecoderStatus(&state)
	// Whether GIFs play by themselves until the user says so. A scripted window does not ask the
	// desktop it happens to run on.
	motionReader: ^motion.Reader
	if script == nil {
		motionReader = motion.start(wakeProc, &wake)
	}
	defer motion.stop(motionReader)
	// How long until something is to be done about the pictures in view
	// (State_updatePicturesInView), or -1.
	picturesWait := time.Duration(-1)
	// How long until a stream that left the screen is paused (State_videoUpdateWanted), or -1.
	videoWantedWait := i64(-1)
	// How long until a throttled mark-read may go out (State_updateReadMarkers), or -1.
	readMarkerWait := time.Duration(-1)
	// Voice meters and speaking dots change with no event. While they are on screen the loop
	// wakes every VOICE_REDRAW_INTERVAL_MS to compare what they would show with what the last
	// frame drew, and redraws only on a change: an idle voice session renders nothing.
	voicePollAtMS: u64

	running := true
	for running {
		if script != nil {
			// Between frames, so pushed input reaches the next frame like real input.
			UIScriptRunner_step(script, &ctx, window, &state)
			if script.finished {
				break
			}
		}
		ui.Input_reset(&ctx.input)
		redraw := ctx.needsFrame
		timeout := i32(0)
		if !redraw {
			waitMS := u64(IDLE_MAX_WAIT_MS)
			if ctx.nextDeadlineMS != ui.NO_DEADLINE {
				now := ui.clockMS(&ctx)
				waitMS = ctx.nextDeadlineMS > now ? min(waitMS, ctx.nextDeadlineMS - now) : 0
			}
			if wakeProc == nil {
				waitMS = min(waitMS, WAKE_FALLBACK_POLL_MS)
			}
			if script != nil {
				waitMS = min(waitMS, UI_SCRIPT_TICK_MS)
			}
			if readMarkerWait >= 0 {
				waitMS = min(waitMS, u64(time.duration_milliseconds(readMarkerWait)) + 1)
			}
			if picturesWait > 0 {
				waitMS = min(waitMS, u64(time.duration_milliseconds(picturesWait)) + 1)
			} else if picturesWait == 0 {
				waitMS = 0
			}
			// GIFs (#142): the next picture of one.
			playWait := State_picturesPlayWait(
				&state,
				state.videoUI.drawnVisible,
				time.tick_now(),
			)
			if playWait >= 0 {
				waitMS = min(waitMS, u64(time.duration_milliseconds(playWait)) + 1)
			}
			if State_newAccountIsBusy(&state) {
				waitMS = min(waitMS, NEW_ACCOUNT_POLL_MS)
			}
			if len(state.keySeals) > 0 {
				waitMS = min(waitMS, KEY_SEAL_POLL_MS)
			}
			if chainsWait := State_roomChainsNextWaitMS(&state); chainsWait >= 0 {
				waitMS = min(waitMS, u64(chainsWait))
			}
			if state.linkHandoffWatch || len(raiseWatch.path) > 0 {
				waitMS = min(waitMS, LINK_HANDOFF_POLL_MS)
			}
			// Video (#207): a debounced subscription or a local stream to look after.
			if videoWait := State_videoNextDeadlineMS(&state); videoWait >= 0 {
				waitMS = min(waitMS, u64(videoWait))
			}
			// #208: a stream that left the screen pauses on time, and a picture that arrived
			// sooner than the pacing allows is drawn when it may be.
			if videoWantedWait >= 0 {
				waitMS = min(waitMS, u64(videoWantedWait))
			}
			_, videoRedrawWait := videoRedrawDecision(
				state.videoUI.framePending,
				state.videoUI.drawnVisible,
				state.videoUI.drawnMaxFps,
				state.videoUI.lastVideoFrameMS,
				u64(SDL.GetTicks()),
			)
			if videoRedrawWait >= 0 {
				waitMS = min(waitMS, u64(videoRedrawWait))
			}
			if State_voiceNeedsRedraws(&state) {
				now := u64(SDL.GetTicks())
				waitMS = voicePollAtMS > now ? min(waitMS, voicePollAtMS - now) : 0
			}
			timeout = i32(waitMS)
		}

		event: SDL.Event
		if SDL.WaitEventTimeout(&event, timeout) {
			for {
				appTrackWindowFocus(&state, &event, script != nil)
				if appHandleVoiceEvent(&state, &event, ui.hasTextFocus(&ctx)) {
					redraw = true
				}
				if appHandleDropEvent(&state, &event) {
					redraw = true
				}
				// Camera hotplug and permission: a removed camera ends its source.
				if videoCameraHandleEvent(&event) {
					redraw = true
				}
				// A new picture in the frame store (#208): drawn below, paced.
				if videoWake.eventType != 0 && u32(event.type) == videoWake.eventType {
					_ = VideoFrameStore_takeWake(State_videoStore(&state))
					state.videoUI.framePending = true
				}
				if appHandlePictureEvent(&state, &event) {
					redraw = true
				}
				if handleAppEvent(&ctx, &event, &wake, &running) {
					redraw = true
				}
				if !SDL.PollEvent(&event) {
					break
				}
			}
		}
		if !running {
			break
		}
		if State_drainNetworkEvents(&state) {
			redraw = true
		}
		if ui.updateSystemFonts(&ctx) {
			redraw = true
		}
		// The message cache (#85): files that were read, and what was written.
		if State_pollMessageCache(&state) {
			redraw = true
		}
		// Room messages that waited for what just came (#79). Before the sync, which looks at them
		// too.
		if State_roomChainsReopenDue(&state) {
			redraw = true
		}
		// What this device missed is fetched into it (message_sync_state.odin).
		if State_messageSyncTick(&state) {
			redraw = true
		}
		// Attachments (F4): transfer progress onto the chips and cards, then the file dialogs'
		// answers (picked files, where to save).
		if State_pollTransfers(&state) {
			redraw = true
		}
		if reduced, settled := motion.result(motionReader);
		   State_desktopMotion(&state, reduced, !settled) {
			redraw = true
		}
		if State_pollPictures(&state, time.tick_now()) {
			redraw = true
		}
		if State_pollFileDialogs(&state) {
			redraw = true
		}
		// Key backups (#84): a finished key derivation, and wiping what Settings → Keys held
		// once it has left the screen.
		if State_pollKeyBackup(&state) {
			redraw = true
		}
		// The account's passphrase (#86): the same.
		if State_pollAccountPassphrase(&state) {
			redraw = true
		}
		if State_pollNewAccount(&state) {
			redraw = true
		}
		if State_pollDeleteEverything(&state) {
			redraw = true
		}
		// A link another process passed on shows its confirmation, in front of the browser it was
		// opened in. A scripted window stays where it is.
		if State_pollLinkHandoff(&state) {
			redraw = true
			if script == nil && WindowRaises_takeLink(&raises, time.tick_now()) {
				fmt.eprintln("[Info] A haychat link brought the window to the front")
				windowRaise(window)
			} else if script == nil {
				fmt.eprintln("[Info] Another haychat link so soon only asks for attention")
				windowAskAttention(window)
			}
		}
		if WindowRaiseWatch_poll(&raiseWatch) {
			fmt.eprintln("[Info] Another start of HayChat on this profile asked for this window")
			windowRaise(window)
		}
		// Encrypted voice (voice_e2ee.odin): timed rotations, epoch grace and key requests.
		State_voiceE2EETick(&state)
		// Video (video_state.odin): a portal share that opened, streams whose source ended, and
		// subscriptions whose debounce passed.
		State_videoTick(&state)
		// Key requests that failed go out again (e2ee_retry.odin, #285).
		if State_e2eeTick(&state) {
			redraw = true
		}
		// Message reports (message_reports.odin): lists that waited for a pause.
		State_messageReportsTick(&state)
		// Encrypted rooms (room_chains.odin): chain retries whose back-off passed (#78), the next
		// forwards, and the key stores that this frame changed (#79).
		State_roomChainsTick(&state)
		if State_voiceDevicesTick(&state) {
			redraw = true
		}
		// After the events and the network: both the window's key and a voice join or leave
		// change what push-to-talk follows.
		if State_voiceSyncPushToTalk(&state, ui.hasTextFocus(&ctx)) {
			redraw = true
		}
		if ctx.nextDeadlineMS != ui.NO_DEADLINE && ui.clockMS(&ctx) >= ctx.nextDeadlineMS {
			redraw = true
		}
		if State_voiceRedrawDue(&state, u64(SDL.GetTicks()), &voicePollAtMS) {
			redraw = true
		}
		// Video on screen redraws on the frame store's wake, at most at the fastest visible
		// stream's rate (design 9.3); hidden video never redraws.
		drawsAtMS := u64(SDL.GetTicks())
		videoRedrawNow, _ := videoRedrawDecision(
			state.videoUI.framePending,
			state.videoUI.drawnVisible,
			state.videoUI.drawnMaxFps,
			state.videoUI.lastVideoFrameMS,
			drawsAtMS,
		)
		if videoRedrawNow {
			redraw = true
		}
		if !state.videoUI.drawnVisible {
			state.videoUI.framePending = false
		}
		// GIFs (#142) change with a frame that is drawn anyway, and ask for one of their own at
		// most once in a beat.
		played := State_playPictures(
			&state,
			redraw,
			state.videoUI.drawnVisible,
			time.tick_now(),
		)
		if redraw || played {
			ui.beginFrame(&ctx)
			viewApp(&state, &ctx)
			ui.endFrame(&ctx)
			// The frame drew every new picture.
			state.videoUI.framePending = false
			// From when it was decided: a GIF's new picture can wait for the frame before it,
			// which must not make video slower.
			state.videoUI.lastVideoFrameMS = drawsAtMS
			if played {
				State_notePictureDrawn(
					&state,
					!redraw,
					processorTime(),
					state.voice.status != .Idle,
					time.tick_now(),
				)
			}
		}
		if state.everything.closes {
			break
		}
		// What the frame drew becomes the quality each stream is asked for (design 9.2).
		videoWantedWait = State_videoUpdateWanted(&state, u64(SDL.GetTicks()))
		// After the events and the frame's actions, so a conversation just opened or a message
		// just arrived in the open one is marked read without waiting for another event.
		readMarkerWait = State_updateReadMarkers(&state, time.tick_now())
		picturesWait = State_updatePicturesInView(
			&state,
			windowIsSeen(SDL.GetWindowFlags(window)),
			state.windowFocused && !viewPicturesAreCovered(&state, &ctx),
			time.tick_now(),
		)
		free_all(context.temp_allocator)
	}
	if script != nil {
		UIScriptRunner_stop(script, "the window was closed before the script finished")
	}
	return true
}

// Follows the window's input focus for State.windowFocused. A scripted window stays focused.
@(private = "file")
appTrackWindowFocus :: proc(state: ^State, event: ^SDL.Event, scripted: bool) {
	#partial switch event.type {
	case .WINDOW_FOCUS_GAINED:
		state.windowFocused = true
	case .WINDOW_FOCUS_LOST:
		if !scripted {
			// While the conversation still counts as viewed: send a throttled mark-read now,
			// or the messages seen in the last second would count neither as read nor unread.
			State_flushReadMarkers(state, time.tick_now())
		}
		state.windowFocused = scripted
	}
}

// Push-to-talk and audio hotplug. Here the push-to-talk key is read from the window's own
// key events, and losing focus releases it, because the key-up then goes to another window;
// the global monitor covers other windows (State_voiceSyncPushToTalk combines the two after
// the events). textFocused says a text field had keyboard focus in the last frame: a
// push-to-talk key that types is then left to the text field (voicePushToTalkKeyEvent).
// Returns true when the event needs a new frame.
@(private = "file")
appHandleVoiceEvent :: proc(state: ^State, event: ^SDL.Event, textFocused: bool) -> bool {
	#partial switch event.type {
	case .KEY_DOWN, .KEY_UP:
		if event.key.repeat || state.voicePanel.capturingKey {
			return false
		}
		change, held := voicePushToTalkKeyEvent(
			State_voicePushToTalkKeycode(state),
			event.key.key,
			event.type == .KEY_DOWN,
			state.voice.pushToTalkWindowHeld,
			textFocused,
		)
		if change {
			state.voice.pushToTalkWindowHeld = held
		}
	case .WINDOW_FOCUS_LOST:
		state.voice.pushToTalkWindowHeld = false
	case .WINDOW_FOCUS_GAINED:
		return State_voiceRetryMicrophone(state)
	case .AUDIO_DEVICE_ADDED, .AUDIO_DEVICE_REMOVED:
		voiceSDLDeviceEvent(event^)
		State_voiceAudioDevicesChanged(state)
		return true
	}
	return false
}

// A file dropped on the window goes to the composer on screen (attachments plan F4). Returns
// true when the event needs a new frame.
@(private = "file")
appHandleDropEvent :: proc(state: ^State, event: ^SDL.Event) -> bool {
	if event.type != .DROP_FILE || event.drop.data == nil {
		return false
	}
	State_dropFile(state, string(event.drop.data))
	return true
}

// The renderer lost its textures. The pictures (#142) are decoded again from memory.
@(private = "file")
appHandlePictureEvent :: proc(state: ^State, event: ^SDL.Event) -> bool {
	#partial switch event.type {
	case .RENDER_DEVICE_RESET, .RENDER_DEVICE_LOST:
		State_pictureSurfacesLost(state)
		return true
	}
	return false
}

// Returns true when the event needs a new frame.
@(private = "file")
handleAppEvent :: proc(
	ctx: ^ui.Context,
	event: ^SDL.Event,
	wake: ^AppWake,
	running: ^bool,
) -> bool {
	#partial switch event.type {
	case .QUIT, .WINDOW_CLOSE_REQUESTED:
		running^ = false
		return false
	}
	if wake.eventType != 0 && u32(event.type) == wake.eventType {
		// Network events are drained after the event batch.
		sync.atomic_store(&wake.pending, false)
		return false
	}
	return ui.handleEvent(ctx, event)
}
