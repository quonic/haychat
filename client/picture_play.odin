package client

// GIFs that play (#142, docs/plan/2026-12-24-image-previews.md section 7). pictures.odin has the
// files and picture_show.odin the still pictures; a GIF is one of those first, and only then is it
// decided here whether it moves.
//
// - It plays while at least half of it is in view in the window the user works in, and nothing
//   covers the chat (State_updatePlayingPictures): PICTURES_PLAYING_MAX at once, the lowest ones.
//   When one of these ends, it stops at once. Its decoder then waits on a full pipe, and is ended
//   after PICTURE_PLAY_KEPT, or as soon as another GIF needs its place.
// - A process for each (picturehost, Mode.Play) sends picture after picture. Here are the one on
//   screen, as the texture of the still picture, and the next one.
// - One clock for all of them (State_playPictures): the window draws at most once in a beat because
//   of GIFs, however many play, and while it shows video they change with the video's own frames.
//   Where drawing takes much of the processor, the beat is longer (State_notePictureDrawn).
// - All of them together get PICTURE_PLAY_PROCESSOR of one processor core. The ones that need
//   little keep their speed, and the others share what is left and play slower. Pictures that come
//   late are not caught up.
// - One that flashes stops before its fourth flash within a second (client/flash), and does
//   not start by itself any more while the client runs, wherever the same file is. A picture is
//   shown only after a thread of its own has counted it (picture_flash_worker.odin). Until then
//   the GIF waits. The count goes by the size on screen, so after a change of that, as when the
//   larger view opens, a GIF stands still for a while and is counted anew (PictureLoad_restsFor).
// - The user has the last word: a click stops one or lets it play (State_togglePicture), whatever
//   the setting says, and also one that flashes, until it goes from memory. The setting is
//   picture_play_animations, and without it the desktop's own (client/motion).

import "../common"
import "core:fmt"
import "core:slice"
import "core:time"
import "flash"
import "picture"
import "picturehost"

PICTURES_PLAYING_MAX :: picturehost.PLAY_SLOTS
PICTURE_PLAY_BEAT :: picture.ANIMATION_BEAT_MS * time.Millisecond
// The least between two frames in which GIFs change, however often the window draws: a little less
// than a beat, so that video at 30 pictures a second never leaves one out.
PICTURE_PLAY_GAP :: PICTURE_PLAY_BEAT - 3 * time.Millisecond
// How long a decoder whose GIF has stopped waits for it to go on.
PICTURE_PLAY_KEPT :: 10 * time.Second
// When a decoder crashes that has played for so long, most GIFs have been seen to their end many
// times. So it need not be the file, and the GIF starts again, once.
PICTURE_PLAYED_WELL :: time.Minute
// Of a processor core, for all GIFs together. Their decoders also have a low priority.
PICTURE_PLAY_PROCESSOR :: 0.5

// Where the window has no graphics card, each frame of it takes 15 to 25 ms of the processor. Above
// the first number GIFs take the longer beat, and below the second they take it no more.
PICTURE_PLAY_SLOW_BEAT :: 100 * time.Millisecond
PICTURE_DRAWING_SLOW :: 8 * time.Millisecond
PICTURE_DRAWING_FAST :: 5 * time.Millisecond
// The GIFs that are remembered because they flash; then the oldest are forgotten.
PICTURES_FLASHING_MAX :: 1024
// Frames that the mean goes over.
PICTURE_DRAWING_SAMPLES :: 20

// What keeps a GIF from playing by itself, whatever the setting says.
PictureStill :: enum u8 {
	None,
	Flashes, // the user can still play it
	Broken, // its decoder failed: not tried again
}

// What the user said about one GIF.
PictureChoice :: enum u8 {
	None,
	Play,
	Pause,
}

PicturePlayer :: struct {
	id:       picturehost.JobID,
	next:     []u8, // the picture after the one on screen, once it is here (owned)
	nextTime: time.Duration, // how long next is to be shown
	due:      time.Tick, // when next may be shown
	// How long the picture on screen is to be shown, and the processor time that one takes, a mean.
	shownFor: time.Duration,
	cost:     time.Duration,
	counting: time.Duration, // and that its flashes take, a mean too
	pictures: int, // that have come
	since:    time.Tick, // when the first one did
	paused:   bool,
	pausedAt: time.Tick,
	large:    bool, // for the larger view (picture_large.odin), whose surface it changes
}

// The last picture of a GIF that is on screen: which player showed it, when, and how large it was
// drawn, in points.
PictureShown :: struct {
	by:    picturehost.JobID,
	at:    time.Tick,
	drawn: [2]f32,
	// Its flashes are counted from this one on, and it replaced another: no count has that change.
	anew:  bool,
}

// The pictures for the next frame, while their flashes are counted.
PictureCounting :: struct {
	worker:     ^PictureFlashWorker, // from the first GIF that plays
	onThisSide: bool, // without a thread, for tests
	asked:      bool, // its batch has pictures that are not on screen yet
	askedAt:    time.Tick,
	// When the window draws a frame for them. In one that it draws anyway they can be sooner.
	drawAt:     time.Tick,
}

// How much of the processor a frame of the window takes (State_notePictureDrawn).
PictureDrawing :: struct {
	// The client's processor time after the last frame, and when that was.
	before:  Maybe(time.Duration),
	at:      time.Tick,
	mean:    time.Duration,
	samples: int,
	slow:    bool,
	counted: time.Duration, // what counting flashes has used since the last frame
}

// ── What plays ───────────────────────────────────────────────────

// Whether GIFs play by themselves. While the desktop has not said whether it wants less motion,
// they do not.
State_picturesPlay :: proc(state: ^State) -> bool {
	pictures := &state.pictures
	return Config_picturesPlay(state.config, pictures.motionReduced || pictures.motionAwaited)
}

// What the desktop has said (client/motion), or that it may still say it soon. Returns whether
// that is new.
State_desktopMotion :: proc(state: ^State, reduced, awaited: bool) -> bool {
	pictures := &state.pictures
	if reduced == pictures.motionReduced && awaited == pictures.motionAwaited {
		return false
	}
	pictures.motionReduced = reduced
	pictures.motionAwaited = awaited
	return true
}

// Whether the GIF is to move when there is a place for it.
State_pictureWantsToPlay :: proc(state: ^State, load: PictureLoad) -> bool {
	if !load.animated || load.surface.handle == nil || load.still == .Broken {
		return false
	}
	switch load.choice {
	case .Play:
		return true
	case .Pause:
		return false
	case .None:
	}
	return(
		load.still == .None &&
		State_picturesPlay(state) &&
		!State_pictureSenderHasStruck(state, load.ref) \
	)
}

// Stops a GIF, or lets it play. For the user.
State_togglePicture :: proc(state: ^State, ref: AttachmentFileRef) {
	load := State_picture(state, ref)
	if load == nil || !load.animated || load.still == .Broken {
		return
	}
	// What its label says.
	load.choice = State_pictureMotion(state, load^) == .Plays ? .Pause : .Play
	// One that waits for a place gets it.
	state.pictures.clicks += 1
	load.clicked = state.pictures.clicks
	if load.still == .Flashes {
		load.mayFlash = true // its label says that it does
	}
	state.pictures.news = true
}

// Chooses what plays, from what the last frame drew; for every turn of the UI loop, after its
// frame. active says whether the user sees the chat and works in its window.
State_updatePlayingPictures :: proc(state: ^State, active: bool, now: time.Tick) {
	pictures := &state.pictures
	for &load in pictures.loads {
		if !slice.contains(pictures.halfInView[:], load.ref) {
			load.seenSince = nil
		} else if load.seenSince == nil {
			load.seenSince = now
		}
	}
	chosen: [PICTURES_PLAYING_MAX]AttachmentFileRef
	count := 0
	for count < len(chosen) {
		// The one the user clicked last, and without one the lowest.
		best: ^PictureLoad
		for ref in pictures.halfInView {
			load := State_picture(state, ref)
			if load != nil &&
			   !slice.contains(chosen[:count], ref) &&
			   State_pictureWantsToPlay(state, load^) &&
			   (best == nil || load.clicked > best.clicked) {
				best = load
			}
		}
		if best == nil {
			break
		}
		chosen[count] = best.ref
		count += 1
	}
	for &load in pictures.loads {
		plays := slice.contains(chosen[:count], load.ref)
		if plays != load.plays {
			load.plays = plays
			pictures.news = true // its label changes
		}
		player := load.player
		// It stands still while the larger view waits for its own picture, which replaces this one.
		waits := picturesIsLarge(pictures, load.ref) && State_largePictureIsWanted(state)
		switch {
		case player == nil:
		case plays && active && !waits:
			if player.paused {
				player.paused = false
				player.due = now
			}
		case !player.paused:
			player.paused = true
			player.pausedAt = now
		case time.tick_diff(player.pausedAt, now) >= PICTURE_PLAY_KEPT:
			picturesEndPlayer(pictures, &load)
		}
	}
	if active {
		for ref in chosen[:count] {
			State_startPlayer(state, State_picture(state, ref), now)
		}
	}
}

@(private = "file")
State_startPlayer :: proc(state: ^State, load: ^PictureLoad, now: time.Tick) {
	pictures := &state.pictures
	large := picturesIsLarge(pictures, load.ref) && pictures.large.surface.handle != nil
	if load.player != nil {
		if load.player.large == large {
			return
		}
		picturesEndPlayer(pictures, load)
	}
	if load.status != .Loaded ||
	   // Not for each one that the user scrolls past.
	   PictureLoad_playerWait(load^, now) > 0 ||
	   State_pictureStatusNow(state) != .Ready ||
	   // The larger view comes first: its picture is on its way.
	   (picturesIsLarge(pictures, load.ref) && State_largePictureIsWanted(state)) ||
	   // It is being decoded for another display scale, or a player that was ended has not let go
	   // of the file yet.
	   picturesJobOf(pictures, load.ref) != nil {
		return
	}
	running := 0
	longest: ^PictureLoad
	for &other in pictures.loads {
		if other.player == nil {
			continue
		}
		running += 1
		if other.player.paused &&
		   (longest == nil ||
				   time.tick_diff(other.player.pausedAt, longest.player.pausedAt) > 0) {
			longest = &other
		}
	}
	if running >= PICTURES_PLAYING_MAX {
		if longest == nil {
			return // not while at most that many are chosen
		}
		picturesEndPlayer(pictures, longest)
	}
	box := large ? pictures.large.decodedFor : load.decodedFor
	job := picturehost.Job {
		mode      = .Play,
		file      = load.data,
		boxWidth  = box.width,
		boxHeight = box.height,
	}
	load.player = new(PicturePlayer)
	load.player.large = large
	load.player.id = pictures.decoder.submit(pictures.decoder.data, job)
	append(
		&pictures.jobs,
		PictureJob{id = load.player.id, ref = load.ref, box = box, plays = true},
	)
}

// Ends its decoder and frees what it sent. The GIF keeps the picture that is on screen.
picturesEndPlayer :: proc(pictures: ^Pictures, load: ^PictureLoad) {
	if load.player == nil {
		return
	}
	pictures.decoder.cancel(pictures.decoder.data, load.player.id)
	if pictures.counting.worker != nil {
		PictureFlashWorker_forget(pictures.counting.worker, load.player.id)
	}
	common.wipeAndDeleteBytes(&load.player.next)
	free(load.player)
	load.player = nil
}

// ── Its pictures ─────────────────────────────────────────────────

// What the GIF's player changes: the chat's picture, or that of the larger view.
@(private = "file")
picturesPlayedSurface :: proc(pictures: ^Pictures, load: PictureLoad) -> PictureSurface {
	return load.player.large ? pictures.large.surface : load.surface
}

// Takes what the decoder of a GIF sent, and its pixels with it. Returns whether the view shows
// something else now.
State_playerAnswered :: proc(
	state: ^State,
	load: ^PictureLoad,
	result: ^picturehost.Result,
	now: time.Tick,
) -> bool {
	pictures := &state.pictures
	player := load.player
	#partial switch result.outcome {
	case .Shown:
		// The host has checked all of this, but nothing else stands between a decoder in
		// someone's hands and the graphics driver.
		surface := picturesPlayedSurface(pictures, load^)
		if result.width != surface.width ||
		   result.height != surface.height ||
		   len(result.pixels) != result.width * result.height * 4 ||
		   result.delayMS < picture.ANIMATION_BEAT_MS ||
		   player.next != nil {
			State_pictureCannotPlay(state, load, "its decoder sent something else", now)
			return true
		}
		player.next = result.pixels
		result.pixels = nil
		player.nextTime = time.Duration(result.delayMS) * time.Millisecond
		if player.pictures == 0 {
			player.since, player.due = now, now
			player.cost = result.processor
		} else {
			player.cost += (result.processor - player.cost) / 4
		}
		player.pictures += 1
		return false
	case .Cancelled, .Unavailable:
		// Nothing about the GIF.
		picturesEndPlayer(pictures, load)
		return false
	case .Crashed:
		// Not for .TimedOut: a player goes after everything else, so on a busy computer that is
		// nobody's fault. One that worked all that time has crashed: the kernel ended it.
		playedWell :=
			player.pictures > 0 && time.tick_diff(player.since, now) >= PICTURE_PLAYED_WELL
		if playedWell && !load.restarted {
			load.restarted = true
			logPlayerEnd(player^, "Crashed", now, "starts again, once")
			picturesEndPlayer(pictures, load)
			return false
		}
		State_pictureStrike(state, load^)
	}
	State_pictureCannotPlay(state, load, fmt.tprint(result.outcome), now)
	return true
}

// Nothing on screen says why a GIF stands still. The log never says whose or which one it was.
@(private = "file")
logPlayerEnd :: proc(player: PicturePlayer, why: string, now: time.Tick, then: string) {
	played := player.pictures > 0 ? time.tick_diff(player.since, now) : 0
	fmt.eprintfln(
		"[Warning] A GIF stopped after %.0f s and %d pictures (%s) and %s",
		time.duration_seconds(played),
		player.pictures,
		why,
		then,
	)
}

@(private = "file")
State_pictureCannotPlay :: proc(
	state: ^State,
	load: ^PictureLoad,
	why: string,
	now: time.Tick,
) {
	logPlayerEnd(load.player^, why, now, "stays still")
	load.still = .Broken
	load.plays = false
	picturesEndPlayer(&state.pictures, load)
}

// Has the pictures that are due counted, asks for the ones after them, and shows what is counted.
// drawing says that the window draws a frame now whatever this returns, and withVideo that video is
// on screen, whose frames GIFs wait for. Returns whether there is something new to draw.
State_playPictures :: proc(
	state: ^State,
	drawing: bool,
	withVideo: bool,
	now: time.Tick,
) -> (
	changed: bool,
) {
	counting := &state.pictures.counting
	if counting.asked && (drawing || time.tick_diff(counting.drawAt, now) >= 0) {
		changed = State_showCountedPictures(state, now)
	}
	if counting.asked || !drawing && State_picturesPlayWait(state, withVideo, now) != 0 {
		return
	}
	State_countPictures(state, withVideo, now)
	// Without a thread they are counted already.
	return State_showCountedPictures(state, now) || changed
}

// Hands the pictures that are due to the worker.
@(private = "file")
State_countPictures :: proc(state: ^State, withVideo: bool, now: time.Tick) {
	pictures := &state.pictures
	counting := &pictures.counting
	if time.tick_diff(pictures.playedAt, now) < PICTURE_PLAY_GAP {
		return
	}
	for &load in pictures.loads {
		player := load.player
		if player == nil || player.paused || player.next == nil ||
		   time.tick_diff(player.due, now) < 0 {
			continue
		}
		drawn, top := State_pictureDrawn(state, load)
		if rests := PictureLoad_restsFor(load, drawn, now); rests > 0 {
			player.due = time.tick_add(now, rests)
			continue
		}
		if counting.worker == nil {
			counting.worker = PictureFlashWorker_create(
				state.networkWake,
				state.networkWakeData,
				threaded = !counting.onThisSide,
			)
		}
		same := load.shown.by == player.id
		if same && load.shown.drawn != drawn {
			PictureFlashWorker_forget(counting.worker, player.id)
			same = false
		}
		load.shown.anew = !same && load.shown.by != 0
		load.shown.by = player.id
		load.shown.drawn = drawn
		surface := picturesPlayedSurface(pictures, load)
		append(
			&counting.worker.batch,
			PictureToCount {
				id = player.id,
				pixels = player.next,
				width = surface.width,
				height = surface.height,
				drawn = drawn,
				top = top,
				free = load.mayFlash,
			},
		)
		player.next = nil
		counting.asked = true
		player.shownFor = player.nextTime
		// From when it was due, so that the beat does not slow it down; from now when it is late.
		shown := time.tick_diff(player.due, now) < PICTURE_PLAY_BEAT ? player.due : now
		player.due = time.tick_add(shown, State_picturePlayPeriod(state, player))
		// It is decoded meanwhile.
		pictures.decoder.next(pictures.decoder.data, player.id)
	}
	if !counting.asked {
		return
	}
	counting.askedAt = now
	counting.drawAt = time.tick_add(pictures.playedAt, State_picturePlayBeat(state))
	if withVideo {
		// Its next frame has them.
		counting.drawAt = time.tick_add(now, 2 * PICTURE_PLAY_BEAT)
	}
	pictures.playedAt = now
	PictureFlashWorker_ask(counting.worker, now)
}

// How long a GIF has to stand still before its next picture, or 0. For another player, or when it
// is drawn larger or smaller than before, its flashes are counted from the beginning. No count has
// the change to the first picture then, so that one is alone in its second: it comes when the last
// one is a second old, and the next one a second after it.
@(private = "file")
PictureLoad_restsFor :: proc(load: PictureLoad, drawn: [2]f32, now: time.Tick) -> time.Duration {
	same := load.shown.by == load.player.id && load.shown.drawn == drawn
	if same && !load.shown.anew {
		return 0
	}
	if drawn == {} && !load.mayFlash {
		return PICTURE_PLAY_BEAT // the larger view has not drawn it yet
	}
	return PictureLoad_shownLately(load, now)
}

// How long until what a player showed last is a second old, or 0: until then no change that no
// count has may follow. 0 too for one that the user lets flash.
PictureLoad_shownLately :: proc(load: PictureLoad, now: time.Tick) -> time.Duration {
	if load.mayFlash || load.shown.by == 0 {
		return 0
	}
	return max(flash.TIME - time.tick_diff(load.shown.at, now), 0)
}

// Shows what was counted, and stops the GIFs that flash. Returns whether there was something.
@(private = "file")
State_showCountedPictures :: proc(state: ^State, now: time.Tick) -> (changed: bool) {
	pictures := &state.pictures
	counting := &pictures.counting
	if !counting.asked || !PictureFlashWorker_counted(counting.worker) {
		return false
	}
	late := time.tick_diff(counting.askedAt, now)
	for one in counting.worker.batch {
		pictures.drawing.counted += one.took
		load: ^PictureLoad
		for &other in pictures.loads {
			if other.player != nil && other.player.id == one.id {
				load = &other
			}
		}
		if load == nil {
			continue // it has ended meanwhile
		}
		// One that was paused meanwhile shows it too: it counts as shown.
		changed = true
		player := load.player
		if one.tooMuch {
			load.still = .Flashes
			State_pictureNoteFlashing(state, load.ref)
			load.choice = .None
			load.plays = false
			picturesEndPlayer(pictures, load)
			continue
		}
		surface := picturesPlayedSurface(pictures, load^)
		if !pictures.surfaces.update(
			pictures.surfaces.data,
			surface.handle,
			one.pixels,
			surface.width,
			surface.height,
		) {
			State_pictureCannotPlay(state, load, "the window did not take its picture", now)
			continue
		}
		load.shown.at = now
		player.counting += (one.took - player.counting) / 4
		if late > 2 * PICTURE_PLAY_BEAT {
			// It stays as long as it should.
			player.due = time.tick_add(player.due, late)
		}
	}
	PictureFlashWorker_shown(counting.worker, now)
	counting.asked = false
	return
}

// Another copy of the file stands still from the start, and so does this one when it comes back.
State_pictureNoteFlashing :: proc(state: ^State, ref: AttachmentFileRef) {
	file, ok := State_attachmentFile(state, ref)
	if !ok || State_pictureIsKnownToFlash(state, ref) {
		return
	}
	flashing := &state.pictures.flashing
	if len(flashing) >= PICTURES_FLASHING_MAX {
		ordered_remove(flashing, 0)
	}
	append(flashing, file.sha256)
}

State_pictureIsKnownToFlash :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	file, ok := State_attachmentFile(state, ref)
	return ok && slice.contains(state.pictures.flashing[:], file.sha256)
}

// How long until State_playPictures has something to do when nothing else makes the window draw: 0
// when it has, -1 when nothing plays, or the next picture is not here or not counted yet. The
// decoder and the worker wake the window then.
State_picturesPlayWait :: proc(state: ^State, withVideo: bool, now: time.Tick) -> time.Duration {
	pictures := &state.pictures
	if pictures.counting.asked {
		if !PictureFlashWorker_counted(pictures.counting.worker) {
			return -1
		}
		return max(time.tick_diff(now, pictures.counting.drawAt), 0)
	}
	beatLeft := time.tick_diff(
		now,
		time.tick_add(pictures.playedAt, State_picturePlayBeat(state)),
	)
	wait := time.Duration(-1)
	for load in pictures.loads {
		player := load.player
		if player == nil || player.paused || player.next == nil {
			continue
		}
		left := time.tick_diff(now, player.due)
		if withVideo {
			left += PICTURE_PLAY_BEAT
		}
		left = max(left, beatLeft, 0)
		if wait < 0 || left < wait {
			wait = left
		}
	}
	return wait
}

@(private = "file")
State_picturePlayBeat :: proc(state: ^State) -> time.Duration {
	return state.pictures.drawing.slow ? PICTURE_PLAY_SLOW_BEAT : PICTURE_PLAY_BEAT
}

// How long until a decoder may start, or one that waits is ended, or -1.
State_picturesPlayersWait :: proc(state: ^State, now: time.Tick) -> time.Duration {
	wait := time.Duration(-1)
	for load in state.pictures.loads {
		left := time.Duration(-1)
		switch {
		case load.player == nil && load.plays:
			// One that may start and has not waits for something else, which wakes the window.
			if wait := PictureLoad_playerWait(load, now); wait > 0 {
				left = wait
			}
		case load.player != nil && load.player.paused:
			left = max(PICTURE_PLAY_KEPT - time.tick_diff(load.player.pausedAt, now), 0)
		}
		if left >= 0 && (wait < 0 || left < wait) {
			wait = left
		}
	}
	return wait
}

// How long it has yet to stay in view before its decoder may start, or 0.
@(private = "file")
PictureLoad_playerWait :: proc(load: PictureLoad, now: time.Tick) -> time.Duration {
	since := load.seenSince.? or_else now
	return max(PICTURE_IN_VIEW_TIME - time.tick_diff(since, now), 0)
}

// How large the picture is on screen, and how far down in the window, in points.
@(private = "file")
State_pictureDrawn :: proc(state: ^State, load: PictureLoad) -> (size: [2]f32, top: f32) {
	if picturesIsLarge(&state.pictures, load.ref) {
		return state.pictures.large.drawn, state.pictures.large.top
	}
	top = load.top
	file, ok := State_attachmentFile(state, load.ref)
	if !ok {
		return
	}
	spaceWidth, spaceHeight := pictureSpace(file^)
	size.x, size.y = pictureFitSpace(
		load.surface.realWidth,
		load.surface.realHeight,
		spaceWidth,
		spaceHeight,
	)
	return
}

// ── The processor ────────────────────────────────────────────────

// How long the picture on screen stays so that all GIFs that play keep within their share.
@(private = "file")
State_picturePlayPeriod :: proc(state: ^State, player: ^PicturePlayer) -> time.Duration {
	costs, times: [PICTURES_PLAYING_MAX]time.Duration
	count, own := 0, 0
	for load in state.pictures.loads {
		if load.player == nil || load.player.paused || count == len(costs) {
			continue
		}
		if load.player == player {
			own = count
		}
		costs[count] = load.player.cost + load.player.counting
		times[count] = load.player.shownFor
		count += 1
	}
	return picturePlayPeriod(costs[:count], times[:count], own)
}

// The same for the GIF at index, by what a picture of each costs and how long each is to be shown.
// The ones that need less than their part leave the rest to the others.
picturePlayPeriod :: proc(costs, times: []time.Duration, index: int) -> time.Duration {
	left, others := PICTURE_PLAY_PROCESSOR, len(costs)
	served: [PICTURES_PLAYING_MAX]bool
	for changed := true; changed && others > 0; {
		changed = false
		part := left / f64(others)
		for cost, other in costs {
			if served[other] || f64(cost) > part * f64(times[other]) {
				continue
			}
			served[other] = true
			changed = true
			// A picture of no time at all does not come (picture.Frame_isValid).
			left -= f64(cost) / f64(max(times[other], 1))
			others -= 1
		}
	}
	if served[index] {
		return times[index]
	}
	return time.Duration(f64(costs[index]) * f64(others) / left)
}

// After a frame of the window while a GIF plays. forGIFs says that nothing else asked for it, and
// processor is what the client has used since it started, 0 where that is not known. The clock does
// not tell a computer without a graphics card, because other threads draw there, nor does the
// renderer's name. Nothing is learned in a call, whose own work would count.
State_notePictureDrawn :: proc(
	state: ^State,
	forGIFs: bool,
	processor: time.Duration,
	inCall: bool,
	now: time.Tick,
) {
	drawing := &state.pictures.drawing
	before, known := drawing.before.?
	recent := time.tick_diff(drawing.at, now) < time.Second
	counted := drawing.counted
	drawing.before = processor
	drawing.at = now
	drawing.counted = 0
	if processor == 0 || inCall {
		drawing.before = nil
		return
	}
	if !known || !recent || !forGIFs {
		return
	}
	took := max(processor - before - counted, 0) // that is not drawing
	drawing.samples = min(drawing.samples + 1, PICTURE_DRAWING_SAMPLES)
	drawing.mean += (took - drawing.mean) / time.Duration(drawing.samples)
	if drawing.samples == PICTURE_DRAWING_SAMPLES {
		drawing.slow =
			drawing.mean > (drawing.slow ? PICTURE_DRAWING_FAST : PICTURE_DRAWING_SLOW)
	}
}
