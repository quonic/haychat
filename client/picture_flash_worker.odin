package client

// The thread that counts the flashes of the GIFs that play (#142, client/flash): for a large
// picture that takes longer than the window may wait.
//
// There is one batch at a time, the pictures that the window is to show together. The two sides
// take turns with it: the window fills it and asks (PictureFlashWorker_ask), the thread says for
// each picture whether it is too much and wakes the window, and the window shows the others and
// says when that was (PictureFlashWorker_shown). So no picture is on screen that was not counted,
// and the next ones are counted from when these really came. The thread starts with the first GIF
// that plays.

import "../common"
import "core:sync"
import "core:thread"
import "core:time"
import "flash"
import "picturehost"

PictureToCount :: struct {
	id:            picturehost.JobID, // of its GIF's player
	pixels:        []u8, // width * height, RGBA (owned)
	width, height: int,
	drawn:         [2]f32, // how large it is in the window, in points
	top:           f32, // and how far down
	free:          bool, // the user lets this GIF flash: it is not counted
	// The answer: whether the window would flash too much with it, and how long the thread worked
	// on that.
	tooMuch:       bool,
	took:          time.Duration,
}

PictureFlashTurn :: enum u8 {
	Window,
	Thread,
	Counted, // the window's, with answers in it
}

PictureFlashWorker :: struct {
	thread:   ^thread.Thread, // nil: whoever asks counts
	wake:     NetworkWorkerEventQueuedProc,
	wakeData: rawptr,
	window:   flash.Window, // the thread's
	batch:    [dynamic]PictureToCount, // turn says whose
	asked:    time.Tick,
	shown:    Maybe(time.Tick), // when the last batch got on screen
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	// Under mutex.
	turn:     PictureFlashTurn,
	ended:    [dynamic]picturehost.JobID, // GIFs that the thread may forget
	stopping: bool,
}

// It never moves, hence the pointer. Without a thread of its own, for tests or because there is
// none to be had, each answer is there at once.
PictureFlashWorker_create :: proc(
	wake: NetworkWorkerEventQueuedProc,
	wakeData: rawptr,
	threaded := true,
) -> ^PictureFlashWorker {
	worker := new(PictureFlashWorker)
	worker.wake = wake
	worker.wakeData = wakeData
	if threaded {
		worker.thread = thread.create_and_start_with_data(worker, pictureFlashRun, context)
	}
	return worker
}

PictureFlashWorker_destroy :: proc(worker: ^PictureFlashWorker) {
	if worker.thread != nil {
		{
			sync.guard(&worker.mutex)
			worker.stopping = true
			sync.cond_signal(&worker.cond)
		}
		thread.join(worker.thread)
		thread.destroy(worker.thread)
	}
	flash.Window_destroy(&worker.window)
	for &one in worker.batch {
		common.wipeAndDeleteBytes(&one.pixels)
	}
	delete(worker.batch)
	delete(worker.ended)
	free(worker)
}

// Has the batch counted, for a frame at this time or a little later.
PictureFlashWorker_ask :: proc(worker: ^PictureFlashWorker, now: time.Tick) {
	worker.asked = now
	if worker.thread == nil {
		PictureFlashWorker_count(worker)
		worker.turn = .Counted
		return
	}
	sync.guard(&worker.mutex)
	worker.turn = .Thread
	sync.cond_signal(&worker.cond)
}

// Whether the batch has its answers.
PictureFlashWorker_counted :: proc(worker: ^PictureFlashWorker) -> bool {
	sync.guard(&worker.mutex)
	return worker.turn == .Counted
}

// The window has shown the pictures of the batch that were not too much, and there may be a new
// one.
PictureFlashWorker_shown :: proc(worker: ^PictureFlashWorker, now: time.Tick) {
	for &one in worker.batch {
		common.wipeAndDeleteBytes(&one.pixels)
	}
	clear(&worker.batch)
	worker.shown = now
	sync.guard(&worker.mutex)
	worker.turn = .Window
}

// A GIF has ended. What it showed still counts for a second.
PictureFlashWorker_forget :: proc(worker: ^PictureFlashWorker, id: picturehost.JobID) {
	if worker.thread == nil {
		flash.Window_forget(&worker.window, u64(id))
		return
	}
	sync.guard(&worker.mutex)
	append(&worker.ended, id)
	sync.cond_signal(&worker.cond)
}

@(private = "file")
pictureFlashRun :: proc(data: rawptr) {
	common.setThreadName("hc-gifflash")
	worker := (^PictureFlashWorker)(data)
	left := false // of GIFs that have ended
	for {
		asked := false
		{
			sync.guard(&worker.mutex)
			for !worker.stopping && worker.turn != .Thread && len(worker.ended) == 0 {
				if !left {
					sync.cond_wait(&worker.cond, &worker.mutex)
				} else if !sync.cond_wait_with_timeout(&worker.cond, &worker.mutex, flash.TIME) {
					break
				}
			}
			if worker.stopping {
				return
			}
			for id in worker.ended {
				flash.Window_forget(&worker.window, u64(id))
			}
			clear(&worker.ended)
			asked = worker.turn == .Thread
		}
		if !asked {
			// Nothing may play for a long time now, and their pictures are megabytes. The next
			// batch can be of a frame that began a little earlier than now.
			old := time.tick_add(time.tick_now(), -flash.TIME)
			left = flash.Window_forgetOld(&worker.window, old)
			continue
		}
		PictureFlashWorker_count(worker)
		left = true
		free_all(context.temp_allocator)
		{
			sync.guard(&worker.mutex)
			worker.turn = .Counted
		}
		if worker.wake != nil {
			worker.wake(worker.wakeData)
		}
	}
}

// Gives the batch its answers. For the thread.
PictureFlashWorker_count :: proc(worker: ^PictureFlashWorker) {
	if shown, ok := worker.shown.?; ok {
		flash.Window_shownAt(&worker.window, shown)
	}
	flash.Window_nextFrame(&worker.window, worker.asked)
	for &one in worker.batch {
		if one.free {
			continue
		}
		before := threadProcessorTime()
		one.tooMuch = flash.Window_show(
			&worker.window,
			u64(one.id),
			one.pixels,
			one.width,
			one.height,
			one.drawn,
			one.top,
		)
		if worker.thread != nil {
			one.took = max(threadProcessorTime() - before, 0)
		}
	}
}
