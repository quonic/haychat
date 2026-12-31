package client

// The transmit gate (voice-rooms-design.md section 2.3): mute, push-to-talk and voice
// activity. Pure code, fed one 20 ms frame level at a time, so attack, hangover and the
// push-to-talk tail are unit-tested on synthetic levels.

import "core:math"

VoiceGateMode :: enum u8 {
	VoiceActivity,
	PushToTalk,
}

// The three VAD constants were checked with dev/voice-manual-test.sh (H8, numbers in
// docs/voice-manual-test.md). −45 dBFS passes 98 % of speech at −36 dBFS and none of a
// −50 dBFS noise floor; −50 dBFS would hear more of a −47 dBFS voice but never closed over that
// floor. An attack of one frame starts spurts 10 ms sooner but opened on 20 of 20 5 ms taps
// (two frames: 5 of 20) and let a −50 dBFS floor through. A 200 ms hangover clipped no word
// ends either, but split sentences into more spurts, each losing its attack frame: these numbers
// are from before the look-back (VoiceGateResult.lookBack, #35).
VOICE_VAD_DEFAULT_THRESHOLD_DB :: f32(-45)
// Frames in a row above the threshold before the gate opens (40 ms).
VOICE_VAD_ATTACK_FRAMES :: 2
// Frames below the threshold still sent after speech, so word endings are not clipped
// (300 ms).
VOICE_VAD_HANGOVER_FRAMES :: 15
// Frames still sent after the push-to-talk key is released (200 ms).
VOICE_PTT_TAIL_FRAMES :: 10
// The level reported for digital silence.
VOICE_LEVEL_FLOOR_DB :: f32(-100)

VoiceGate :: struct {
	open:       bool,
	aboveCount: int,
	belowCount: int,
	tailCount:  int,
}

VoiceGateInput :: struct {
	mode:                 VoiceGateMode,
	levelDB:              f32,
	thresholdDB:          f32,
	muted:                bool,
	pttHeld:              bool,
	// Set while noise suppression runs (voice_capture.odin): RNNoise's speech probability for
	// the frame. Voice activity then needs both the level and a probability of at least
	// VOICE_VAD_SPEECH_PROBABILITY, so loud noise RNNoise did not fully remove (a fan, typing)
	// does not open the gate. Without it the level alone decides, as before.
	hasSpeechProbability: bool,
	speechProbability:    f32,
}

VoiceGateResult :: struct {
	// Send this frame.
	transmit:   bool,
	// Send the frame before this one first: it was the first loud one, held back until the
	// second one opened the gate (#35). Only voice activity sets it, and the frames of an attack
	// follow each other unmuted and in that mode, so what was said before a mute ended or before
	// the push-to-talk key went down never gets out this way (VoiceGate_restartAttack).
	lookBack:   bool,
	// This is the last frame of the talk spurt; it carries common.VOICE_FRAME_FLAG_END_OF_SPURT.
	endOfSpurt: bool,
}

// VoiceGate_update feeds one frame and says whether to send it. Mute closes the gate at
// once without an end-of-spurt frame, because sending even one more frame after the user
// muted would leak audio; receivers end the spurt by timeout instead.
VoiceGate_update :: proc(gate: ^VoiceGate, input: VoiceGateInput) -> VoiceGateResult {
	if input.muted {
		gate^ = {}
		return {}
	}
	switch input.mode {
	case .PushToTalk:
		gate.aboveCount = 0
		gate.belowCount = 0
		if input.pttHeld {
			gate.open = true
			gate.tailCount = 0
			return {transmit = true}
		}
		if !gate.open {
			return {}
		}
		gate.tailCount += 1
		if gate.tailCount >= VOICE_PTT_TAIL_FRAMES {
			gate.open = false
			gate.tailCount = 0
			return {transmit = true, endOfSpurt = true}
		}
		return {transmit = true}
	case .VoiceActivity:
		gate.tailCount = 0
		loud := input.levelDB >= input.thresholdDB
		if input.hasSpeechProbability {
			loud &&= input.speechProbability >= VOICE_VAD_SPEECH_PROBABILITY
		}
		if !gate.open {
			gate.aboveCount = loud ? gate.aboveCount + 1 : 0
			if gate.aboveCount >= VOICE_VAD_ATTACK_FRAMES {
				lookBack := gate.aboveCount > 1
				gate.open = true
				gate.aboveCount = 0
				gate.belowCount = 0
				return {transmit = true, lookBack = lookBack}
			}
			return {}
		}
		if loud {
			gate.belowCount = 0
			return {transmit = true}
		}
		gate.belowCount += 1
		if gate.belowCount >= VOICE_VAD_HANGOVER_FRAMES {
			gate.open = false
			gate.belowCount = 0
			return {transmit = true, endOfSpurt = true}
		}
		return {transmit = true}
	}
	return {}
}

// VoiceGate_restartAttack makes voice activity count loud frames from the next one on. The engine
// calls it for a mute or a change of mode that came and went between two frames, which
// VoiceGate_update never sees. An open gate stays as it is, so a spurt keeps its hangover and its
// end-of-spurt frame.
VoiceGate_restartAttack :: proc(gate: ^VoiceGate) {
	gate.aboveCount = 0
}

// voiceFrameLevelDB is the frame's RMS level in dBFS, floored at VOICE_LEVEL_FLOOR_DB.
voiceFrameLevelDB :: proc(samples: []f32) -> f32 {
	if len(samples) == 0 {
		return VOICE_LEVEL_FLOOR_DB
	}
	sum: f64
	for sample in samples {
		sum += f64(sample) * f64(sample)
	}
	rms := math.sqrt(sum / f64(len(samples)))
	if rms <= 1e-5 {
		return VOICE_LEVEL_FLOOR_DB
	}
	return max(f32(20 * math.log10(rms)), VOICE_LEVEL_FLOOR_DB)
}
