// Which clips stand still because they flash (#142): plays them to the count that the client asks
// before it shows a picture of a GIF (client/flash), and prints for each one with which picture it
// stops, counted from 0, or -1: by how often each pixel turns by itself, by four flashes in a
// second, by the simpler count of these, and by all of them, as in the client. With --together all
// of them play in one window, one below the other, and the first one that stops is what counts.
// With --times it plays them to the end instead and prints what the count took: ms for the pictures
// of a frame, on average and at most, and how much of its bounds (flash.BOUNDS) at most.
//
//   odin build dev/tools/gif-flashes -o:speed -out:build/gif-flashes/count
//   build/gif-flashes/count [--times] [--together] CLIP...
//
// clips.py makes the clips, asks this program, and prints how many of each kind stop. A clip is a
// Head and its pictures, RGBA, one after the other.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import "../../../client/flash"

// The bytes of a clip begin with this, lowest byte first.
Head :: struct {
	width, height: u32, // of its pictures, in pixels
	pictures:      u32,
	delay:         u32, // ms that each is shown
	drawn:         [2]f32, // how large it is in the window, in points
	loops:         u32, // how often it is played
}

Clip :: struct {
	path:       string,
	using head: Head,
	data:       []u8, // the head too
}

// The client does not change GIFs more often (PICTURE_PLAY_BEAT).
BEAT_MS :: 33
// Between two GIFs in the window, in points: a message's name and the space around it.
BETWEEN :: 40

main :: proc() {
	paths := make([dynamic]string)
	times, together := false, false
	for argument in os.args[1:] {
		switch argument {
		case "--times":
			times = true
		case "--together":
			together = true
		case:
			append(&paths, argument)
		}
	}
	for first := 0; first < len(paths); first += together ? len(paths) : 1 {
		clips := make([dynamic]Clip)
		for path in together ? paths[:] : paths[first:][:1] {
			append(&clips, read(path))
		}
		fmt.printf("%s", paths[first])
		if times {
			stopsAt, cost := play(clips[:], {}, toTheEnd = true)
			fmt.printf(" stops %d, mean %.2f ms, slowest %.2f ms", stopsAt, cost.mean, cost.slowest)
			fmt.printf(", work %.1f %%", 100 * f64(cost.work) / f64(flash.BOUNDS.work))
			fmt.printf(", bytes %.1f %%", 100 * f64(cost.bytes) / f64(flash.BOUNDS.searchBytes))
			fmt.printf(", parts %.1f %%", 100 * f64(cost.parts) / f64(flash.BOUNDS.partBytes))
		} else {
			for without in ([]bit_set[flash.Count] {
					{.InASecond, .AtOnce},
					{.Often, .AtOnce},
					{.Often, .InASecond},
					{},
				}) {
				stopsAt, _ := play(clips[:], without)
				fmt.printf(" %d", stopsAt)
			}
		}
		fmt.println()
		for clip in clips {
			delete(clip.data)
		}
		delete(clips)
	}
}

read :: proc(path: string) -> (clip: Clip) {
	data, error := os.read_entire_file(path, context.allocator)
	clip.path, clip.data = path, data
	if error == nil && len(data) >= size_of(Head) {
		mem.copy(&clip.head, raw_data(data), size_of(Head))
	}
	bytes := int(clip.width) * int(clip.height) * 4 * int(clip.pictures)
	if bytes == 0 || len(data) != size_of(Head) + bytes {
		fmt.eprintfln("%s: no clip", path)
		os.exit(1)
	}
	return
}

Cost :: struct {
	mean, slowest: f64, // ms for a frame
	work, bytes:   int, // of Search
	parts:         int, // bytes
}

// Shows them as the client does, each picture when it is due. stopsAt: with which picture of the
// one that stops first. toTheEnd: goes on when one stops, for the times.
play :: proc(
	clips: []Clip,
	without: bit_set[flash.Count],
	toTheEnd := false,
) -> (
	stopsAt: int,
	cost: Cost,
) {
	window := flash.Window {
		without = without,
	}
	defer flash.Window_destroy(&window)
	start := time.tick_now()
	shown := make([]int, len(clips)) // how many pictures of each
	defer delete(shown)
	stopsAt = -1
	frames := 0
	for {
		// When the next one is due. Those that are due at the same time are seen together.
		due :: proc(clip: Clip, shown: int) -> int {
			if shown >= int(clip.pictures * clip.loops) {
				return max(int)
			}
			return shown * max(int(clip.delay), BEAT_MS)
		}
		now := max(int)
		for clip, index in clips {
			now = min(now, due(clip, shown[index]))
		}
		if now == max(int) {
			break
		}
		before := time.tick_now()
		at := time.tick_add(start, time.Duration(now) * time.Millisecond)
		flash.Window_nextFrame(&window, at)
		top: f32
		work, bytes := 0, 0
		for clip, index in clips {
			if due(clip, shown[index]) == now {
				size := int(clip.width) * int(clip.height) * 4
				picture := shown[index] % int(clip.pictures)
				tooMuch := flash.Window_show(
					&window,
					u64(index),
					clip.data[size_of(Head) + picture * size:][:size],
					int(clip.width),
					int(clip.height),
					clip.drawn,
					top,
				)
				if tooMuch && stopsAt < 0 {
					stopsAt = shown[index]
				}
				shown[index] += 1
				work, bytes = max(work, window.search.work), max(bytes, window.search.bytes)
			}
			top += clip.drawn.y + BETWEEN
		}
		took := time.duration_milliseconds(time.tick_since(before))
		frames += 1
		cost.mean += took
		cost.slowest = max(cost.slowest, took)
		cost.work, cost.bytes = max(cost.work, work), max(cost.bytes, bytes)
		parts := 0
		for part in window.parts {
			parts += len(part.sums) * size_of(u32)
		}
		cost.parts = max(cost.parts, parts)
		free_all(context.temp_allocator)
		if stopsAt >= 0 && !toTheEnd {
			break
		}
	}
	cost.mean /= f64(frames)
	return
}
