package client

// Which frame a speaker's delay is given back with, and how (#345). JitterBuffer_canGiveBack says
// that the delay is not needed; here one frame of background is left out for it: 20 ms between two
// words, with a short fade into the next frame. Pure code on one speaker's decoded frames, before
// its volume and the mix, so nobody else's voice decides. Without such a frame the delay stays.
//
// The numbers were measured with speech over noise, hum and typing through Opus
// (docs/voice-manual-test.md, Delay Given Back).

import "core:math"

// Background is at most this much louder than the quietest frame of the last 10 to 20 s ...
// A frame of speech this quiet was still 1 to 4 dB below the noise it was in; with 4 dB, at some
// noise levels it was as loud as the noise.
VOICE_BACKGROUND_ABOVE_QUIETEST_DB :: f32(3)
// ... and at least this much quieter than the loudest one, so a steady tone and music without
// pauses have no background. A fixed level would not do: a microphone's gate stays open just where
// the noise is above VOICE_VAD_DEFAULT_THRESHOLD_DB.
VOICE_BACKGROUND_BELOW_LOUDEST_DB :: f32(10)
VOICE_BACKGROUND_BLOCK_FRAMES :: 500
// The fade from the frame left out into the next one. Without it the cut can be heard in hum (12 dB
// above what is around it over 1.2 kHz); 10 and 20 ms gained nothing and would take more of a word
// that begins in the next frame.
VOICE_GIVE_BACK_FADE_SAMPLES :: 5 * VOICE_SAMPLES_PER_MS

// The levels of a speaker's decoded frames: this block's and the last one's.
VoiceBackground :: struct {
	frames:         int,
	quietestDB:     f32,
	loudestDB:      f32,
	lastQuietestDB: f32,
	lastLoudestDB:  f32,
}

VoiceBackground_init :: proc(background: ^VoiceBackground) {
	background^ = {
		quietestDB     = math.F32_MAX,
		loudestDB      = VOICE_LEVEL_FLOOR_DB,
		lastQuietestDB = math.F32_MAX,
		lastLoudestDB  = VOICE_LEVEL_FLOOR_DB,
	}
}

// Notes a decoded frame's level and says whether the frame is background.
VoiceBackground_note :: proc(background: ^VoiceBackground, levelDB: f32) -> bool {
	if background.frames == VOICE_BACKGROUND_BLOCK_FRAMES {
		lastQuietestDB, lastLoudestDB := background.quietestDB, background.loudestDB
		VoiceBackground_init(background)
		background.lastQuietestDB = lastQuietestDB
		background.lastLoudestDB = lastLoudestDB
	}
	background.frames += 1
	background.quietestDB = min(background.quietestDB, levelDB)
	background.loudestDB = max(background.loudestDB, levelDB)
	quietestDB := min(background.quietestDB, background.lastQuietestDB)
	loudestDB := max(background.loudestDB, background.lastLoudestDB)
	return(
		levelDB <= quietestDB + VOICE_BACKGROUND_ABOVE_QUIETEST_DB &&
		levelDB <= loudestDB - VOICE_BACKGROUND_BELOW_LOUDEST_DB \
	)
}

// Leaves frame out for next: it becomes next, faded in from its own start, so it still follows the
// frame before it without a step.
voiceFadeInto :: proc(frame, next: []f32) {
	copy(frame[VOICE_GIVE_BACK_FADE_SAMPLES:], next[VOICE_GIVE_BACK_FADE_SAMPLES:])
	for &sample, index in frame[:VOICE_GIVE_BACK_FADE_SAMPLES] {
		share := (f32(index) + 0.5) / VOICE_GIVE_BACK_FADE_SAMPLES
		sample += (next[index] - sample) * share
	}
}
