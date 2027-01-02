package toneanalysis

// Tone analysis for the voice tests and the live voice proof (voice-rooms-design.md 6.1 and
// 6.2): find a test tone's frequency and level with Goertzel filters, so CI needs neither sox
// nor numpy. The client's tests use it through client/voice_analysis.odin, and
// dev/tools/voice-check uses it on recordings. Like client/opus it knows no HayChat types.
//
// Pass criteria: the dominant frequency within ±5 Hz of the target, the target bin at least
// 20 dB above the median bin, and the RMS level within 6 dB of the expected level.

import "core:math"
import "core:slice"

TOLERANCE_HZ :: 5.0
MIN_SNR_DB :: 20.0
RMS_TOLERANCE_DB :: 6.0
// At most half a second at 48 kHz is analysed: a Hann window that long has a main lobe of
// ±4 Hz, so a coarse scan in 4 Hz steps cannot step over a tone.
MAX_SAMPLES :: 24000
// The coarse scan's range and step; the fine scan then searches ±step around the peak.
SCAN_MIN_HZ :: 50.0
SCAN_MAX_HZ :: 4050.0
COARSE_STEP_HZ :: 4.0
FINE_STEP_HZ :: 0.25
// Levels below this count as no signal at all.
LEVEL_FLOOR_DB :: -200.0

ToneAnalysis :: struct {
	dominantHz: f64,
	// Power at the target frequency over the median coarse bin, in dB.
	snrDB:      f64,
	rmsDB:      f64,
}

// goertzelPower is the signal power at frequency hz. Pass samples already windowed with
// hannWindow, so leakage from a strong tone does not drown the neighbouring bins.
goertzelPower :: proc(windowed: []f64, sampleRate: f64, hz: f64) -> f64 {
	n := len(windowed)
	if n == 0 {
		return 0
	}
	coefficient := 2 * math.cos(2 * math.PI * hz / sampleRate)
	s1, s2: f64
	for sample in windowed {
		s0 := sample + coefficient * s1 - s2
		s2 = s1
		s1 = s0
	}
	return (s1 * s1 + s2 * s2 - coefficient * s1 * s2) / f64(n * n)
}

hannWindow :: proc(samples: []f32, allocator := context.temp_allocator) -> []f64 {
	windowed := make([]f64, len(samples), allocator)
	n := len(samples)
	for sample, index in samples {
		weight := n > 1 ? 0.5 - 0.5 * math.cos(2 * math.PI * f64(index) / f64(n - 1)) : 1
		windowed[index] = f64(sample) * weight
	}
	return windowed
}

powerDB :: proc(power: f64) -> f64 {
	return 10 * math.log10(max(power, 1e-20))
}

rmsDB :: proc(samples: []f32) -> f64 {
	if len(samples) == 0 {
		return LEVEL_FLOOR_DB
	}
	sum: f64
	for sample in samples {
		sum += f64(sample) * f64(sample)
	}
	return 10 * math.log10(max(sum / f64(len(samples)), 1e-20))
}

// analyze measures samples (mono; at most the middle half second is used) against targetHz.
// Allocates only temporary memory.
analyze :: proc(samples: []f32, sampleRate: f64, targetHz: f64) -> ToneAnalysis {
	middle := samples
	if len(middle) > MAX_SAMPLES {
		start := (len(middle) - MAX_SAMPLES) / 2
		middle = middle[start:][:MAX_SAMPLES]
	}
	window := hannWindow(middle)
	binCount := int((SCAN_MAX_HZ - SCAN_MIN_HZ) / COARSE_STEP_HZ)
	powers := make([]f64, binCount + 1, context.temp_allocator)
	bestHz := f64(SCAN_MIN_HZ)
	bestPower := -1.0
	for index in 0 ..= binCount {
		hz := SCAN_MIN_HZ + f64(index) * COARSE_STEP_HZ
		powers[index] = goertzelPower(window, sampleRate, hz)
		if powers[index] > bestPower {
			bestPower = powers[index]
			bestHz = hz
		}
	}
	coarseHz := bestHz
	for hz := coarseHz - COARSE_STEP_HZ; hz <= coarseHz + COARSE_STEP_HZ; hz += FINE_STEP_HZ {
		power := goertzelPower(window, sampleRate, hz)
		if power > bestPower {
			bestPower = power
			bestHz = hz
		}
	}
	slice.sort(powers)
	median := powers[len(powers) / 2]
	return {
		dominantHz = bestHz,
		snrDB = powerDB(goertzelPower(window, sampleRate, targetHz)) - powerDB(median),
		rmsDB = rmsDB(middle),
	}
}

// sineRMSDB is the RMS level of a sine of the given peak amplitude.
sineRMSDB :: proc(amplitude: f64) -> f64 {
	return 20 * math.log10(amplitude / math.SQRT_TWO)
}

Criteria :: struct {
	targetHz:       f64,
	expectedRMSDB:  f64,
	// Zero values mean TOLERANCE_HZ, MIN_SNR_DB and RMS_TOLERANCE_DB.
	toleranceHz:    f64,
	minSNRDB:       f64,
	rmsToleranceDB: f64,
}

@(private = "file")
Criteria_withDefaults :: proc(criteria: Criteria) -> Criteria {
	result := criteria
	if result.toleranceHz == 0 {
		result.toleranceHz = TOLERANCE_HZ
	}
	if result.minSNRDB == 0 {
		result.minSNRDB = MIN_SNR_DB
	}
	if result.rmsToleranceDB == 0 {
		result.rmsToleranceDB = RMS_TOLERANCE_DB
	}
	return result
}

passes :: proc(analysis: ToneAnalysis, criteria: Criteria) -> bool {
	limits := Criteria_withDefaults(criteria)
	return(
		abs(analysis.dominantHz - limits.targetHz) <= limits.toleranceHz &&
		analysis.snrDB >= limits.minSNRDB &&
		abs(analysis.rmsDB - limits.expectedRMSDB) <= limits.rmsToleranceDB \
	)
}

// ── Recordings ────────────────────────────────────────────────────

// How far below the expected level a 20 ms block may be and still count as tone, so a
// recording's silent stretches (before the speaker joined, after it left) are told apart from
// the tone without knowing where it starts.
ACTIVE_BELOW_EXPECTED_DB :: 20.0
// Trimmed from each end of the tone before measuring, so the codec's onset and the fade of
// a spurt's end do not count against it.
EDGE_TRIM_SECONDS :: 0.1
// The block the activity detector works in: one voice frame.
BLOCK_SECONDS :: 0.02

RecordingCheck :: struct {
	totalSeconds:  f64,
	// The longest stretch of blocks at a tone-like level, and how many separate stretches
	// there were (more than one means a dropout somewhere).
	toneSeconds:   f64,
	toneStart:     f64,
	runs:          int,
	windows:       int,
	// Medians over the analysis windows, and the worst window for each criterion.
	dominantHz:    f64,
	worstOffsetHz: f64,
	snrDB:         f64,
	worstSNRDB:    f64,
	// Over the whole trimmed tone.
	rmsDB:         f64,
	passed:        bool,
	// A static reason when passed is false.
	failure:       string,
}

// checkRecording finds the longest stretch of tone in samples (mono) and checks it against
// criteria in half-second windows: every window must have its dominant frequency within the
// tolerance and an SNR above the minimum, the trimmed tone's RMS must be within the level
// tolerance, and the stretch must last at least minSeconds. Allocates only temporary memory.
checkRecording :: proc(
	samples: []f32,
	sampleRate: f64,
	criteria: Criteria,
	minSeconds: f64,
) -> RecordingCheck {
	limits := Criteria_withDefaults(criteria)
	result := RecordingCheck {
		totalSeconds = f64(len(samples)) / sampleRate,
	}
	block := max(int(sampleRate * BLOCK_SECONDS), 1)
	activeLevel := limits.expectedRMSDB - ACTIVE_BELOW_EXPECTED_DB
	bestStart, bestLength := 0, 0
	runStart, runLength := 0, 0
	for start := 0; start + block <= len(samples); start += block {
		if rmsDB(samples[start:][:block]) >= activeLevel {
			if runLength == 0 {
				runStart = start
				result.runs += 1
			}
			runLength += block
			if runLength > bestLength {
				bestStart, bestLength = runStart, runLength
			}
		} else {
			runLength = 0
		}
	}
	result.toneSeconds = f64(bestLength) / sampleRate
	result.toneStart = f64(bestStart) / sampleRate
	if bestLength == 0 {
		result.rmsDB = rmsDB(samples)
		result.failure = "no tone at the expected level"
		return result
	}

	trim := int(sampleRate * EDGE_TRIM_SECONDS)
	tone := samples[bestStart:][:bestLength]
	if len(tone) > 2 * trim + MAX_SAMPLES {
		tone = tone[trim:len(tone) - trim]
	}
	result.rmsDB = rmsDB(tone)
	windowCount := max(len(tone) / MAX_SAMPLES, 1)
	frequencies := make([]f64, windowCount, context.temp_allocator)
	snrs := make([]f64, windowCount, context.temp_allocator)
	result.worstSNRDB = math.F64_MAX
	for index in 0 ..< windowCount {
		window := tone[index * MAX_SAMPLES:]
		window = window[:min(len(window), MAX_SAMPLES)]
		analysis := analyze(window, sampleRate, limits.targetHz)
		frequencies[index] = analysis.dominantHz
		snrs[index] = analysis.snrDB
		offset := analysis.dominantHz - limits.targetHz
		if abs(offset) > abs(result.worstOffsetHz) {
			result.worstOffsetHz = offset
		}
		result.worstSNRDB = min(result.worstSNRDB, analysis.snrDB)
	}
	result.windows = windowCount
	slice.sort(frequencies)
	slice.sort(snrs)
	result.dominantHz = frequencies[windowCount / 2]
	result.snrDB = snrs[windowCount / 2]

	switch {
	case result.toneSeconds < minSeconds:
		result.failure = "the tone is shorter than the minimum"
	case abs(result.worstOffsetHz) > limits.toleranceHz:
		result.failure = "the dominant frequency is off target"
	case result.worstSNRDB < limits.minSNRDB:
		result.failure = "the tone is not far enough above the noise"
	case abs(result.rmsDB - limits.expectedRMSDB) > limits.rmsToleranceDB:
		result.failure = "the level is off the expected level"
	case:
		result.passed = true
	}
	return result
}

// writeTone fills samples with a sine of the given frequency and peak amplitude.
writeTone :: proc(samples: []f32, sampleRate, hz, amplitude: f64) {
	step := 2 * math.PI * hz / sampleRate
	for &sample, index in samples {
		sample = f32(amplitude * math.sin(step * f64(index)))
	}
}

// ── Noise suppression checks (#170) ───────────────────────────────

// The share of 20 ms blocks, from the quietest up, whose level noiseFloorDB reports: within a
// recording of tone bursts and gaps of about equal length, the 25th percentile lies well inside
// the gaps, away from the edges of the bursts.
NOISE_FLOOR_PERCENTILE :: 0.25

// NoisyTone is the fixture of the noise suppression checks: tone bursts of burstSeconds with
// gaps of gapSeconds between them (starting with a burst), all over white noise at noiseRMSDB
// dBFS RMS. The noise is uniform from a fixed seed, so a fixture is the same on every run and
// platform.
NoisyTone :: struct {
	hz:           f64,
	amplitude:    f64,
	noiseRMSDB:   f64,
	burstSeconds: f64,
	gapSeconds:   f64,
	seed:         u64,
}

// splitmix64: tiny, seedable, the same on every platform.
@(private)
nextRandom :: proc(state: ^u64) -> u64 {
	state^ += 0x9E37_79B9_7F4A_7C15
	z := state^
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return z ~ (z >> 31)
}

// noisyToneBurstAt says whether sample index lies in a burst of fixture.
noisyToneBurstAt :: proc(fixture: NoisyTone, sampleRate: f64, index: int) -> bool {
	period := fixture.burstSeconds + fixture.gapSeconds
	if period <= 0 {
		return true
	}
	return math.mod(f64(index) / sampleRate, period) < fixture.burstSeconds
}

// writeNoisyTone fills samples with fixture.
writeNoisyTone :: proc(samples: []f32, sampleRate: f64, fixture: NoisyTone) {
	step := 2 * math.PI * fixture.hz / sampleRate
	// Uniform noise in ±a has an RMS of a / √3.
	noisePeak := math.pow(10, fixture.noiseRMSDB / 20) * math.sqrt(f64(3))
	state := fixture.seed
	for &sample, index in samples {
		uniform := f64(nextRandom(&state) >> 11) / f64(u64(1) << 53)
		value := (uniform * 2 - 1) * noisePeak
		if noisyToneBurstAt(fixture, sampleRate, index) {
			value += fixture.amplitude * math.sin(step * f64(index))
		}
		sample = f32(value)
	}
}

// noiseFloorDB is the level of the quiet part of a recording of tone bursts: the
// NOISE_FLOOR_PERCENTILE of its 20 ms block levels between the first and the last block at
// activeLevelDB or above, so silence before the speaker joined or after it left does not count.
// blocks is how many blocks that span has (0 when no block is that loud, and floorDB is then
// LEVEL_FLOOR_DB). Allocates only temporary memory.
noiseFloorDB :: proc(
	samples: []f32,
	sampleRate: f64,
	activeLevelDB: f64,
) -> (
	floorDB: f64,
	blocks: int,
) {
	block := max(int(sampleRate * BLOCK_SECONDS), 1)
	count := len(samples) / block
	first, last := -1, -1
	for index in 0 ..< count {
		if rmsDB(samples[index * block:][:block]) >= activeLevelDB {
			if first < 0 {
				first = index
			}
			last = index
		}
	}
	if first < 0 {
		return LEVEL_FLOOR_DB, 0
	}
	blocks = last - first + 1
	levels := make([]f64, blocks, context.temp_allocator)
	for &level, offset in levels {
		level = rmsDB(samples[(first + offset) * block:][:block])
	}
	slice.sort(levels)
	return levels[int(f64(blocks - 1) * NOISE_FLOOR_PERCENTILE)], blocks
}

// The block toneBursts works in: fine enough to see one missing voice frame.
BURST_BLOCK_SECONDS :: 0.005

// One tone burst in a recording, in seconds.
ToneBurst :: struct {
	start:  f64,
	length: f64,
}

// toneBursts finds the tone bursts of a recording, but for the last one, which may be cut off by
// the end of the talk (#345's proof: a burst that a frame of speech was left out of is 20 ms
// shorter). Allocated with allocator.
toneBursts :: proc(
	samples: []f32,
	sampleRate: f64,
	activeLevelDB: f64,
	allocator := context.temp_allocator,
) -> []ToneBurst {
	block := max(int(sampleRate * BURST_BLOCK_SECONDS), 1)
	bursts := make([dynamic]ToneBurst, allocator)
	run := 0
	for start := 0; start + block <= len(samples); start += block {
		if rmsDB(samples[start:][:block]) >= activeLevelDB {
			if run == 0 {
				append(&bursts, ToneBurst{start = f64(start) / sampleRate})
			}
			run += 1
			bursts[len(bursts) - 1].length = f64(run * block) / sampleRate
		} else {
			run = 0
		}
	}
	return bursts[:max(len(bursts) - 1, 0)]
}

// longestPause is how long the longest stretch below activeLevelDB between two at it or above is,
// in seconds (#226's proof: a pause in a shared screen's sound keeps its length). 0 without one.
longestPause :: proc(samples: []f32, sampleRate: f64, activeLevelDB: f64) -> f64 {
	block := max(int(sampleRate * BURST_BLOCK_SECONDS), 1)
	longest, run := 0, 0
	heard := false
	for start := 0; start + block <= len(samples); start += block {
		if rmsDB(samples[start:][:block]) < activeLevelDB {
			run += 1
			continue
		}
		if heard {
			longest = max(longest, run)
		}
		heard = true
		run = 0
	}
	return f64(longest * block) / sampleRate
}

// TONE_LEVEL_BLOCK_SECONDS is the block toneLevelDB measures in.
TONE_LEVEL_BLOCK_SECONDS :: 0.5

// toneLevelDB is the RMS level in dBFS of the hz component of samples alone, from the mean
// Goertzel power of Hann-windowed TONE_LEVEL_BLOCK_SECONDS blocks: a sine of peak amplitude A
// at hz reads sineRMSDB(A) whatever else is in the recording at other frequencies (#171's
// proof measures an echo's residual next to a near-end tone with it). blocks is how many
// blocks were measured; with none the level is LEVEL_FLOOR_DB. Allocates only temporary
// memory.
toneLevelDB :: proc(samples: []f32, sampleRate: f64, hz: f64) -> (levelDB: f64, blocks: int) {
	block := max(int(sampleRate * TONE_LEVEL_BLOCK_SECONDS), 1)
	sum: f64
	for start := 0; start + block <= len(samples); start += block {
		window := hannWindow(samples[start:][:block])
		sum += goertzelPower(window, sampleRate, hz)
		blocks += 1
	}
	if blocks == 0 {
		return LEVEL_FLOOR_DB, 0
	}
	// A Hann window's coherent gain of 1/2 makes a sine of amplitude A read (A / 4)^2 per
	// block, an eighth of its mean square A^2 / 2.
	return powerDB(8 * sum / f64(blocks)), blocks
}
