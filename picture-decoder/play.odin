package picture_decoder

// Mode.Play (#142): a GIF's pictures one after the other, over and over, each shrunk to the
// client's box. Like decode.odin it knows nothing of the process around it, so the tests and the
// fuzzer run what the client gets.
//
// What one picture for the client can cost: a GIF's picture is shown for at least
// picture.ANIMATION_MIN_DELAY_MS, so at most two of them are drawn for each one that is sent, on
// at most picture.PLAYING_PIXELS_MAX pixels, whatever their number in the file.

import "../client/picture"

GIFPlayer :: struct {
	gif:           GIF,
	shrinker:      Shrinker,
	width, height: int, // of pixels
	pixels:        [][4]u8, // GIFPlayer_next's picture, valid until its next call
	drawn:         int, // since the file's first picture
}

// answer is what the client hears first. Only after .Shown is there anything to play.
GIFPlayer_open :: proc(
	player: ^GIFPlayer,
	file: []u8,
	boxWidth, boxHeight: int,
) -> (
	answer: Decoded,
) {
	header, headerOK := picture.readHeader(file)
	answer.format = header.format
	answer.result = .Failed
	if headerOK && !picture.Header_isWithinLimits(header, .Play) {
		answer.result = .TooLarge
		return
	}
	if !headerOK ||
	   header.format != .GIF ||
	   !GIF_open(&player.gif, file, header.width, header.height) ||
	   !GIF_findPicture(&player.gif) {
		return
	}
	width, height := picture.fitInBox(header.width, header.height, boxWidth, boxHeight)
	player.width, player.height = width, height
	player.pixels = make([][4]u8, width * height)
	opened := Shrinker_open(&player.shrinker, header.width, header.height, width, height)
	if player.pixels == nil || !opened {
		return
	}
	return {
		result = .Shown,
		format = .GIF,
		animated = true,
		realWidth = header.width,
		realHeight = header.height,
		width = width,
		height = height,
	}
}

GIFPlayer_close :: proc(player: ^GIFPlayer) {
	GIF_close(&player.gif)
	Shrinker_close(&player.shrinker)
	delete(player.pixels)
	player^ = {}
}

// The next picture is in player.pixels, to be shown for delayMS, which picture.Frame_isValid
// takes. After the file's last one comes its first. False when there is none that can be drawn.
GIFPlayer_next :: proc(player: ^GIFPlayer) -> (delayMS: int, ok: bool) {
	gif := &player.gif
	for delayMS < picture.ANIMATION_BEAT_MS {
		if !GIF_findPicture(gif) || !GIF_drawPicture(gif) {
			if player.drawn == 0 {
				return 0, false
			}
			GIF_rewind(gif)
			player.drawn = 0
			continue
		}
		player.drawn += 1
		// One that is too short is joined with the next: only that one is seen.
		delayMS += gif.delayMS
	}
	Shrinker_shrink(&player.shrinker, GIF_pixels(gif), player.pixels)
	return min(delayMS, int(max(u16))), true
}
