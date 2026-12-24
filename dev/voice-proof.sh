#!/usr/bin/env bash
set -euo pipefail

# Live voice proof between two client processes (voice-rooms-design.md 6.2, H7). It builds
# the client and dev/tools/voice-check, starts headless clients with isolated profiles against
# a running server, and drives them over named pipes (dev/harness-lib.sh):
#
#   1. file path:   B records into a file sink and joins room 1; A sends a 440 Hz tone at 0.5
#                   amplitude with an open gate and joins too. Both must be acknowledged
#                   (voice_participants with recipientJoined, then voice_status joined), and B
#                   must hear A speaking (voice_speaking). After a few seconds A reports its
#                   voice-stats and leaves; B must see A stop and drop out of the room's list,
#                   then reports its own stats and flushes its file. voice-check must find the
#                   tone in B's file, and the counters must show nothing lost on loopback:
#                   A sent at least 95 % of the frames its time in voice calls for, B received
#                   at least 95 % of what A sent, and FEC plus PLC stayed under 2 % of that.
#                   B has no microphone (`voice-source none`, #320): A must see it muted, it
#                   sends nothing with an open gate, and it cannot unmute.
#   1b. noise suppression (#170, #171): N sends tone bursts over white noise (voice-check
#                   --write-noisy-tone: 440 Hz at 0.5 amplitude, 1.5 s on and 1 s off, over
#                   -34 dBFS of noise) from a file with an open gate, with `voice-noise off`,
#                   with `voice-noise on` (RNNoise, the client's rule while echo cancellation is
#                   off) and with `voice-noise on` plus `voice-echo on` (WebRTC's suppressor
#                   behind AEC3, since the wrapper is next to the client), and M records each.
#                   voice-check must find the tone in every recording; the noise floor between
#                   the bursts must stay at or above -50 dBFS without suppression (the noise
#                   really travels; Opus leaves about -42 dBFS of it), fall to -60 dBFS or below
#                   with RNNoise and to -48 dBFS or below with WebRTC's suppressor, and N's
#                   voice-stats must report what ran (noiseSuppression, noiseBackend), with its
#                   time per 20 ms frame.
#   1c. echo cancellation (#171): X sends a 440 Hz tone; Y plays it into a null sink that
#                   `voice-echo-sim 120 0.5` returns into Y's capture 120 ms later at -6 dB, like
#                   a loudspeaker next to the microphone, and Y sends with an open gate; X
#                   records what Y sends. With `voice-echo off` the echo reaches X (about -15
#                   dBFS); with `voice-echo on` the tone's level in the last seconds of X's
#                   recording must fall by at least 20 dB (the echo return loss enhancement,
#                   printed). Then double talk: Y also sends its own 1 kHz tone at 0.1
#                   amplitude, which must reach X within 6 dB while the echo stays 15 dB down.
#                   Y's voice-stats report AEC3's frames, its time per frame and its own ERLE
#                   and delay estimate.
#   2. SDL devices: the same through SDL's audio devices on its disk driver, which needs no
#                   audio server: C captures a 440 Hz file through `voice-source device`
#                   (SDL_AUDIO_DISK_INPUT_FILE) and D plays through `voice-sink device`
#                   (SDL_AUDIO_DISK_OUTPUT_FILE, F32 stereo). voice-check must find the tone in
#                   D's output, and D must have received 95 % of what C sent.
#   3. faults:      the file path again, but F is a client built with
#                   -define:HAYCHAT_TEST_FAULTS=true that drops 5 % of the frames it receives
#                   and delays each kept one by 0-20 ms (HAYCHAT_TEST_VOICE_LOSS and
#                   HAYCHAT_TEST_VOICE_JITTER_MS, client/voice_faults.odin), with a fixed seed.
#                   The pass criteria of voice-rooms-design.md 6.5: voice-check finds the tone
#                   in F's file; FEC plus PLC matches the frames lost (the injected drops plus
#                   any late frames) within 3 frames plus 10 % of the drops; F never heard more
#                   than 2 frames in a row inside the spurt as neither decoded nor rebuilt by
#                   FEC (maxGapRun); and F received at least 95 % of what E sent and the hook
#                   did not drop.
#   3b. delay given back (#345): I (SDL's playback device on the disk driver) and K (file sink)
#                   hear J's open microphone. J sends tone bursts for words (0.8 s, and 0.8 s of
#                   noise at -50 dBFS between them). I and K are the faults build: what arrives
#                   within 100 ms (K: 140 ms) comes at its end, once, so the jitter buffer waits
#                   for it, and the period of 50 s after which a frame of delay may be given back
#                   takes 2 s (HAYCHAT_TEST_VOICE_STALL_MS and HAYCHAT_TEST_VOICE_PERIOD). Both
#                   must have given back (givenBack; one of them three times) and lost nothing. K's
#                   delay (playoutDelayMS over a stretch before the stall, after it and at the
#                   end) must move by 20 ms for each frame waited for (held) and given back, and
#                   by what a busy machine skipped (playoutSkippedMS, J's captureDropped), and
#                   must not end below what the jitter buffer needs (depth). voice-check must find
#                   every burst whole (--bursts) and the noise between them as before.
#   4. one session per user (protocol 13): G and H share one identity key (H's profile is a
#                   copy of G's) but have different device IDs (the copy's `device_id` is
#                   changed in its config.json). G joins room 1, then H joins room 1: G must get
#                   voice_left "joined voice on another device" and go idle without a re-join,
#                   and both must see a participant list that names the user exactly once,
#                   joined only on H.
#   5. encrypted (protocol 21, e2ee-voice-design.md 11.4): admin EA creates an encrypted Admin
#                   invite room for text and voice and adds EB and EC; all three join its voice
#                   and each reports voice_status encrypted and a voice_key accepted from both
#                   others. EA sends the tone; EB and EC record it, voice-check finds it in both
#                   files, and their engines opened frames without a bad tag. EA removes EC: EC
#                   is evicted from voice, EA and EB each accept the other's key at the new
#                   epoch, and the tone keeps reaching EB. After `voice-key-rotate 5` on EA, EB
#                   accepts at least one timed rotation and the tone still reaches it. The relay
#                   forwarded sealed payloads only (the server's NotSealed counter is not read
#                   here: the engines' counters show every frame opened).
#
# dev/live-proof.sh --voice runs it against its throwaway server (and --all, so CI does too).
# HAYCHAT_VOICE_PROOF_SECONDS sets how long A talks while both are joined (default 4), and
# HAYCHAT_VOICE_PROOF_FAULT_SECONDS how long E talks (default 8, so 5 % is about 20 frames).
# HAYCHAT_VOICE_PROOF_FAULTS=0 skips the faults stage and the one after it (delay given back);
# HAYCHAT_TEST_VOICE_SEED changes the faults stage's loss pattern (default 1).
# HAYCHAT_VOICE_PROOF_NOISE=0 skips the noise suppression stage, and
# HAYCHAT_VOICE_PROOF_NOISE_SECONDS sets how long N talks in it (default 6, over two bursts).
# HAYCHAT_VOICE_PROOF_ECHO=0 skips the echo cancellation stage, and
# HAYCHAT_VOICE_PROOF_ECHO_SECONDS sets how long Y talks in each of its rounds (default 8; the
# level is measured over the last half, after AEC3 has converged).
# HAYCHAT_VOICE_PROOF_ENCRYPTED=0 skips the encrypted stage, which
# needs psql (through the HAYCHAT_DATABASE_* variables) to make EA an admin.
#
# Usage: dev/voice-proof.sh [HOST:PORT]   (default 127.0.0.1:12345)

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
server_address=${1:-127.0.0.1:12345}
room_id=1
command_timeout_secs=15
talk_seconds=${HAYCHAT_VOICE_PROOF_SECONDS:-4}
fault_talk_seconds=${HAYCHAT_VOICE_PROOF_FAULT_SECONDS:-8}
run_faults=${HAYCHAT_VOICE_PROOF_FAULTS:-1}
run_encrypted=${HAYCHAT_VOICE_PROOF_ENCRYPTED:-1}
run_noise=${HAYCHAT_VOICE_PROOF_NOISE:-1}
noise_talk_seconds=${HAYCHAT_VOICE_PROOF_NOISE_SECONDS:-6}
run_echo=${HAYCHAT_VOICE_PROOF_ECHO:-1}
echo_talk_seconds=${HAYCHAT_VOICE_PROOF_ECHO_SECONDS:-8}
fault_loss=0.05
fault_jitter_ms=20
fault_seed=${HAYCHAT_TEST_VOICE_SEED:-1}
tone_hz=440
tone_amplitude=0.5
smoke_label=voice

work_dir=$(mktemp -d -t haychat-voice.XXXXXX)
client_bin="$work_dir/haychat-client"
plain_client_bin=$client_bin
faults_client_bin="$work_dir/haychat-client-faults"
check_bin="$work_dir/voice-check"
run_tag=$(date +%s%N)

declare -A client_pid=()
declare -A client_fd=()

on_exit() {
	local status=$? client
	for client in "${!client_pid[@]}"; do
		kill "${client_pid[$client]}" 2>/dev/null || true
	done
	if [[ $status -ne 0 ]]; then
		print_client_output
	fi
	rm -rf -- "$work_dir"
	exit "$status"
}
trap on_exit EXIT

# shellcheck source=dev/harness-lib.sh
source "$repo_dir/dev/harness-lib.sh"

# json_number JSON KEY: the first number under "KEY" in a compact JSON line. The flat summary
# fields of voice-stats come before the nested counters, so the first match is the summary's.
json_number() {
	local pattern="\"$2\":(-?[0-9]+(\\.[0-9]+)?)"
	[[ "$1" =~ $pattern ]] || fail "no \"$2\" in: $1"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

# connected_user_id CLIENT: the userID from the client's first connected line.
connected_user_id() {
	local line
	line=$(wait_for_line "$1" '{"event":"connected",' 0) || fail "client $1 never connected"
	json_number "$line" userID
}

# expect_event CLIENT REGEX START WHAT: waits for an event line after START, echoes it.
expect_event() {
	local client=$1 pattern=$2 start=$3 what=$4 line
	line=$(wait_for_match "$client" "$pattern" "$start") || fail "client $client: $what"
	echo "    $client< $line"
}

# Event line prefixes, as extended regexes.
participants_acked="^\\{\"event\":\"voice_participants\",\"serverID\":[0-9]+,"
participants_acked+="\"roomID\":$room_id,\"recipientJoined\":true,"
speaking_prefix="^\\{\"event\":\"voice_speaking\",\"serverID\":[0-9]+,\"roomID\":$room_id,"

# join_voice CLIENT [ROOM_ID]: voice-join the room (default room 1) and wait for the server's
# acknowledgement of this session (recipientJoined) and the engine running (voice_status
# joined).
join_voice() {
	local client=$1 room=${2:-$room_id} start acked
	start=$(wc -l <"$work_dir/$client.out")
	expect_ok "$client" voice-join "$room"
	acked="^\\{\"event\":\"voice_participants\",\"serverID\":[0-9]+,"
	acked+="\"roomID\":$room,\"recipientJoined\":true,"
	expect_event "$client" "$acked" "$start" "no voice_participants acknowledging the join"
	expect_event "$client" "^\\{\"event\":\"voice_status\",.*\"status\":\"joined\"," "$start" \
		"voice never reached joined"
}

# expect_ratio WHAT ACTUAL EXPECTED PERCENT: ACTUAL must be at least PERCENT % of EXPECTED.
expect_ratio() {
	local what=$1 actual=$2 expected=$3 percent=$4
	if ((actual * 100 < expected * percent)); then
		fail "$what: $actual is under $percent % of $expected"
	fi
	echo "    $what: $actual of $expected (needs $percent %)"
}

# expect_low_repair WHAT FEC PLC RECEIVED: FEC plus PLC under 2 % of RECEIVED (at least 2).
expect_low_repair() {
	local what=$1 fec=$2 plc=$3 received=$4 limit
	limit=$((received / 50))
	((limit >= 2)) || limit=2
	if ((fec + plc > limit)); then
		fail "$what: FEC $fec + PLC $plc is over $limit for $received frames on loopback"
	fi
	echo "    $what: FEC $fec + PLC $plc (limit $limit)"
}

# talk SPEAKER LISTENER SPEAKER_USER LISTENER_USER: the speaker joins after the listener, the
# listener must hear it, and after talk_seconds both report their stats and the speaker
# leaves. Sets speaker_stats and listener_stats.
talk() {
	local speaker=$1 listener=$2 speaker_user=$3 listener_user=$4 start
	join_voice "$listener"
	start=$(wc -l <"$work_dir/$listener.out")
	join_voice "$speaker"
	expect_event "$listener" "${participants_acked}.*\"userID\":$speaker_user," "$start" \
		"never listed $speaker in the room's voice"
	expect_event "$listener" \
		"${speaking_prefix}\"userID\":$speaker_user,\"speaking\":true,\"self\":false\\}$" \
		"$start" "never heard $speaker speaking"
	sleep "$talk_seconds"
	# Both counters while the speaker still talks: a leave stops its frames without an
	# end-of-spurt flag, so the listener conceals the last few (PLC, then silence) and those
	# would count as repairs although nothing was lost.
	expect_ok "$speaker" voice-stats
	speaker_stats=$last_result
	expect_ok "$listener" voice-stats
	listener_stats=$last_result
	start=$(wc -l <"$work_dir/$listener.out")
	expect_ok "$speaker" voice-leave
	expect_event "$listener" \
		"${speaking_prefix}\"userID\":$speaker_user,\"speaking\":false,\"self\":false\\}$" \
		"$start" "never saw $speaker stop speaking"
	# Only the listener is left in the room's voice: one participant object, its own.
	expect_event "$listener" \
		"${participants_acked}\"participants\":\\[\\{\"userID\":$listener_user,[^{}]*\\}\\]\\}$" \
		"$start" "still lists $speaker in the room's voice after it left"
}

# check_counters LABEL [CHECK_PACING]: the thresholds on speaker_stats and listener_stats.
check_counters() {
	local label=$1 check_pacing=${2:-true} sent joined_ms received fec plc
	sent=$(json_number "$speaker_stats" sent)
	joined_ms=$(json_number "$speaker_stats" joinedMS)
	received=$(json_number "$listener_stats" received)
	fec=$(json_number "$listener_stats" fec)
	plc=$(json_number "$listener_stats" plc)
	if [[ "$check_pacing" == true ]]; then
		expect_ratio "[$label] frames sent for ${joined_ms} ms in voice" "$sent" \
			"$((joined_ms / 20))" 95
	fi
	# The listener's stats come just after the speaker's, so the few frames still in flight
	# or in the jitter buffer are well inside the 5 %.
	expect_ratio "[$label] frames received of those sent" "$received" "$sent" 95
	expect_low_repair "[$label] repaired frames" "$fec" "$plc" "$received"
	echo "==> [voice] $label counters: sent $sent in ${joined_ms} ms, received $received," \
		"FEC $fec, PLC $plc, late $(json_number "$listener_stats" late)," \
		"jitter $(json_number "$listener_stats" jitterMS) ms," \
		"depth $(json_number "$listener_stats" depth)," \
		"jitter buffer delay $(json_number "$listener_stats" playoutDelayMS) ms" \
		"(max $(json_number "$listener_stats" playoutDelayMaxMS) ms)"
}

# check_fault_counters: the 6.5 criteria on speaker_stats and listener_stats for the faults
# stage.
check_fault_counters() {
	local sent received fec plc held late injected gap expected tolerance repaired
	sent=$(json_number "$speaker_stats" sent)
	received=$(json_number "$listener_stats" received)
	fec=$(json_number "$listener_stats" fec)
	plc=$(json_number "$listener_stats" plc)
	held=$(json_number "$listener_stats" held)
	late=$(json_number "$listener_stats" late)
	injected=$(json_number "$listener_stats" injectedLoss)
	gap=$(json_number "$listener_stats" maxGapRun)
	((injected > 0)) || fail "[faults] the fault hook dropped nothing: is F a faults build?"
	expect_ratio "[faults] frames received or dropped by the hook of those sent" \
		"$((received + injected))" "$sent" 95
	# Every dropped or late frame is repaired once, by FEC or PLC. The stats are read while E
	# still talks, so a drop of the last few frames may not have been played yet, and a drop
	# of the spurt's very first frame is pre-roll, not a repair: hence the slack. A concealment
	# that only waited for a late frame (held) repairs none.
	expected=$((injected + late))
	repaired=$((fec + plc - held))
	tolerance=$((3 + injected / 10))
	if ((repaired < expected - tolerance || repaired > expected + tolerance)); then
		fail "[faults] FEC $fec + PLC $plc - held $held = $repaired, expected $expected" \
			"(dropped $injected + late $late) within $tolerance"
	fi
	echo "    [faults] FEC $fec + PLC $plc - held $held = $repaired for" \
		"$injected dropped + $late late (tolerance $tolerance)"
	((gap <= 2)) || fail "[faults] $gap frames in a row were concealed or silent (limit 2)"
	echo "    [faults] longest unrepaired run inside the spurt: $gap frames (limit 2)"
	echo "==> [voice] faults counters: sent $sent, received $received, dropped $injected," \
		"FEC $fec, PLC $plc, late $late, silent $(json_number "$listener_stats" silent)," \
		"max gap $gap, jitter $(json_number "$listener_stats" jitterMS) ms," \
		"depth $(json_number "$listener_stats" depth)," \
		"jitter buffer delay $(json_number "$listener_stats" playoutDelayMS) ms" \
		"(max $(json_number "$listener_stats" playoutDelayMaxMS) ms)"
}

# delay_counters LISTENER SENDER: everything that has moved the listener's delay so far, in
# delay_moves, and what it adds up to in milliseconds, in delay_moved: a frame that was waited for
# adds 20 ms and one given back takes them away. On a machine that is too busy, a sink that skipped
# time adds it, and a sender that did takes it away: its frames come that much later (sent_later).
# The listener's voice-stats are in delay_stats.
delay_counters() {
	local held given_back skipped
	expect_ok "$2" voice-stats
	sent_later=$(json_number "$last_result" captureDropped)
	expect_ok "$1" voice-stats
	delay_stats=$last_result
	held=$(json_number "$delay_stats" held)
	given_back=$(json_number "$delay_stats" givenBack)
	skipped=$(json_number "$delay_stats" playoutSkippedMS)
	delay_moves="$held $given_back $skipped $sent_later $(json_number "$delay_stats" faultDelayed)"
	delay_moved=$(awk -v frames="$((held - given_back - sent_later))" -v skipped="$skipped" \
		'BEGIN { printf "%.1f", 20 * frames + skipped }')
}

# mean_delay_over LISTENER SENDER SECONDS: how long the frames that the listener plays in the next
# SECONDS wait between arriving and being decoded, in mean_delay. Measured again when something
# moved the delay meanwhile.
mean_delay_over() {
	local moves frames total attempt
	for attempt in 1 2 3 4 5 6; do
		delay_counters "$1" "$2"
		moves=$delay_moves
		frames=$(json_number "$delay_stats" playoutDelayFrames)
		total=$(json_number "$delay_stats" playoutDelayTotalMS)
		sleep "$3"
		delay_counters "$1" "$2"
		[[ "$delay_moves" != "$moves" ]] || break
		((attempt < 6)) || fail "[delay] $1's delay never kept still for $3 s: $delay_stats"
	done
	mean_delay=$(awk -v frames="$(json_number "$delay_stats" playoutDelayFrames)" \
		-v total="$(json_number "$delay_stats" playoutDelayTotalMS)" \
		-v frames0="$frames" -v total0="$total" \
		'BEGIN { if (frames > frames0) printf "%.1f", (total - total0) / (frames - frames0) }')
	[[ -n "$mean_delay" ]] || fail "$1 played nothing for $3 s: $delay_stats"
}

# check_given_back STATS: the stall held frames back, and the listener gave at least one frame of
# delay back and lost none.
check_given_back() {
	(($(json_number "$1" faultDelayed) >= 1)) || fail "[delay] nothing was stalled: $1"
	(($(json_number "$1" givenBack) >= 1)) || fail "[delay] expected frames given back: $1"
	(($(json_number "$1" lost) == 0 && $(json_number "$1" late) == 0)) ||
		fail "[delay] a frame was lost: $1"
}

cd "$repo_dir"
echo "==> [voice] building the client and dev/tools/voice-check"
odin build client -out:"$client_bin"
odin build dev/tools/voice-check -out:"$check_bin"
# The echo canceller's wrapper (#171) next to the client, as the release ships it, so
# voice-noise on and voice-echo on run WebRTC audio processing.
deploy/build-linux-webrtc-apm.sh "$work_dir"
if [[ "$run_faults" == 1 ]]; then
	odin build client -define:HAYCHAT_TEST_FAULTS=true -out:"$faults_client_bin"
	# The hook must be absent from the normal build: its environment names are not in it.
	if grep -q HAYCHAT_TEST_VOICE_ "$plain_client_bin"; then
		fail "the normal client build contains the voice fault hook"
	fi
	for name in LOSS STALL_MS PERIOD; do
		grep -q "HAYCHAT_TEST_VOICE_$name" "$faults_client_bin" ||
			fail "the HAYCHAT_TEST_FAULTS build lacks HAYCHAT_TEST_VOICE_$name"
	done
fi
min_tone_seconds=$((talk_seconds - 1))

echo "==> [voice] file path: A sends a ${tone_hz} Hz tone, B records it into a file"
start_client a "voice-a-$run_tag"
start_client b "voice-b-$run_tag"
expect_connected a
expect_connected b
user_a=$(connected_user_id a)
user_b=$(connected_user_id b)
sink_file="$work_dir/b.f32"
expect_ok a voice-source "tone:$tone_hz:$tone_amplitude"
expect_ok a voice-gate open
expect_ok b voice-sink "file:$sink_file"
expect_ok b voice-source none
expect_ok b voice-gate open
talk a b "$user_a" "$user_b"
listens_only="${participants_acked}.*\"userID\":$user_b,\"nickname\":\"[^\"]*\",\"muted\":true,"
expect_event a "$listens_only" 0 "never saw B, who has no microphone, muted"
[[ "$listener_stats" == *'"sent":0,'* ]] || fail "[file] B sent something without a microphone"
unmuted=$(client_command b voice-mute off) || fail "[file] no answer to voice-mute off"
[[ "$unmuted" == '{"ok":false,'*'You cannot unmute'* ]] ||
	fail "[file] B could unmute without a microphone: $unmuted"
echo "    b< $unmuted"
expect_ok b voice-flush
flushed_bytes=$(json_number "$last_result" bytes)
((flushed_bytes > 0)) || fail "[file] voice-flush reported an empty file"
"$check_bin" "$sink_file" --freq "$tone_hz" --tolerance 5 --min-seconds "$min_tone_seconds" \
	--amplitude "$tone_amplitude" || fail "[file] voice-check rejected B's recording"
check_counters file
expect_ok b voice-leave
stop_client a
stop_client b
echo "==> [voice] file path passed"

if [[ "$run_noise" == 1 ]]; then
	echo "==> [voice] noise suppression: N sends tone bursts over noise, without suppression," \
		"with RNNoise (echo cancellation off) and with WebRTC's suppressor (echo cancellation on)"
	noisy_file="$work_dir/noisy.f32"
	"$check_bin" --write-noisy-tone "$noisy_file" --freq "$tone_hz" \
		--seconds "$((noise_talk_seconds + 30))" --amplitude "$tone_amplitude" >/dev/null
	saved_talk_seconds=$talk_seconds
	talk_seconds=$noise_talk_seconds
	# off: no suppression; on: the client's rule with echo cancellation off, RNNoise; echo: the
	# same with echo cancellation on, WebRTC's suppressor behind AEC3 (nothing is played, so
	# AEC3 has nothing to cancel).
	for noise_mode in off on echo; do
		# Client names cannot repeat within a run (their pipes stay), so each mode has its own.
		speaker="n$noise_mode"
		listener="m$noise_mode"
		# Display names are at most 32 bytes: two letters of the mode.
		start_client "$speaker" "voice-n-${noise_mode:0:2}-$run_tag"
		start_client "$listener" "voice-m-${noise_mode:0:2}-$run_tag"
		expect_connected "$speaker"
		expect_connected "$listener"
		user_n=$(connected_user_id "$speaker")
		user_m=$(connected_user_id "$listener")
		noise_sink="$work_dir/m-$noise_mode.f32"
		expect_ok "$speaker" voice-source "file:$noisy_file"
		expect_ok "$speaker" voice-gate open
		if [[ "$noise_mode" == off ]]; then
			expect_ok "$speaker" voice-noise off
		else
			expect_ok "$speaker" voice-noise on
		fi
		if [[ "$noise_mode" == echo ]]; then
			expect_ok "$speaker" voice-echo on
		fi
		expect_ok "$listener" voice-sink "file:$noise_sink"
		talk "$speaker" "$listener" "$user_n" "$user_m"
		expect_ok "$listener" voice-flush
		if [[ "$noise_mode" != off ]]; then
			backend=rnnoise
			floor_limit=(--max-floor -60)
			if [[ "$noise_mode" == echo ]]; then
				backend=webrtc
				# WebRTC's noise estimator starts on the fixture's first burst, which the
				# speaker sends from its first frame, and takes about 9 dB off it; the later
				# bursts keep their level, which the --tone-level check below holds it to.
				floor_limit=(--max-floor -48 --level-tolerance 12)
			fi
			[[ "$speaker_stats" == *'"noiseSuppression":"active"'* ]] \
				|| fail "[noise] N does not report noise suppression active: $speaker_stats"
			[[ "$speaker_stats" == *"\"noiseBackend\":\"$backend\""* ]] \
				|| fail "[noise] N does not report $backend suppressing: $speaker_stats"
			echo "    [noise] $backend on N: $(json_number "$speaker_stats" denoisedFrames)" \
				"frames, $(json_number "$speaker_stats" denoiseMeanUS) us per 20 ms frame" \
				"(max $(json_number "$speaker_stats" denoiseMaxUS) us)"
		else
			[[ "$speaker_stats" == *'"noiseSuppression":"off"'* ]] \
				|| fail "[noise] N does not report noise suppression off: $speaker_stats"
			floor_limit=(--min-floor -50)
		fi
		"$check_bin" "$noise_sink" --freq "$tone_hz" --tolerance 5 --min-seconds 1 \
			--amplitude "$tone_amplitude" "${floor_limit[@]}" \
			|| fail "[noise] voice-check rejected M's recording with voice-noise $noise_mode"
		if [[ "$noise_mode" == echo ]]; then
			# The last 4 s hold most of two bursts at about 0.65 duty: -9 dBFS of tone
			# averages to about -11 dBFS there.
			"$check_bin" "$noise_sink" --freq "$tone_hz" --tone-level 4 --min-level -15 \
				|| fail "[noise] the later bursts lost their level behind WebRTC's suppressor"
		fi
		check_counters "noise $noise_mode"
		expect_ok "$listener" voice-leave
		stop_client "$speaker"
		stop_client "$listener"
	done
	talk_seconds=$saved_talk_seconds
	echo "==> [voice] noise suppression passed"
fi

# echo_round MODE NEAR_SOURCE: X (the far end, sending the tone) and Y (playing it back into
# its own capture) join, Y talks for echo_talk_seconds, and X flushes its recording of Y while
# Y still talks. Sets echo_file and echo_stats (Y's voice-stats).
echo_round() {
	local mode=$1 near_source=$2 far="x$1" near="y$1" start user_near
	start_client "$far" "voice-x-${mode:0:2}-$run_tag"
	start_client "$near" "voice-y-${mode:0:2}-$run_tag"
	expect_connected "$far"
	expect_connected "$near"
	user_near=$(connected_user_id "$near")
	echo_file="$work_dir/x-$mode.f32"
	expect_ok "$far" voice-source "tone:$tone_hz:$tone_amplitude"
	expect_ok "$far" voice-gate open
	expect_ok "$far" voice-sink "file:$echo_file"
	expect_ok "$near" voice-source "$near_source"
	expect_ok "$near" voice-gate open
	expect_ok "$near" voice-sink null
	expect_ok "$near" voice-echo-sim 120 0.5
	if [[ "$mode" == off ]]; then
		expect_ok "$near" voice-echo off
	else
		expect_ok "$near" voice-echo on
	fi
	join_voice "$far"
	start=$(wc -l <"$work_dir/$far.out")
	join_voice "$near"
	expect_event "$far" \
		"${speaking_prefix}\"userID\":$user_near,\"speaking\":true,\"self\":false\\}$" \
		"$start" "never heard $near"
	sleep "$echo_talk_seconds"
	expect_ok "$near" voice-stats
	echo_stats=$last_result
	expect_ok "$far" voice-flush
	expect_ok "$near" voice-leave
	expect_ok "$far" voice-leave
	stop_client "$far"
	stop_client "$near"
}

# tone_level FILE HZ [LIMITS...]: the level of HZ alone over the last half of Y's talk.
tone_level() {
	local file=$1 hz=$2 line
	shift 2
	line=$("$check_bin" "$file" --freq "$hz" --tone-level "$((echo_talk_seconds / 2))" "$@") \
		|| fail "[echo] $line"
	echo "    $line" >&2
	[[ "$line" =~ at\ (-?[0-9]+\.[0-9]+)\ dBFS ]] || fail "[echo] no level in: $line"
	printf '%s\n' "${BASH_REMATCH[1]}"
}

if [[ "$run_echo" == 1 ]]; then
	echo "==> [voice] echo cancellation: Y plays X's tone back into its microphone (120 ms," \
		"-6 dB), without and with AEC3, then with Y talking too"
	echo_round off silence
	[[ "$echo_stats" == *'"echoCancellation":"off"'* ]] \
		|| fail "[echo] Y does not report echo cancellation off: $echo_stats"
	echo_off_db=$(tone_level "$echo_file" "$tone_hz" --min-level -21)
	echo_round on silence
	[[ "$echo_stats" == *'"echoCancellation":"active"'* ]] \
		|| fail "[echo] Y does not report echo cancellation active: $echo_stats"
	echo_on_db=$(tone_level "$echo_file" "$tone_hz")
	erle=$(awk -v off="$echo_off_db" -v on="$echo_on_db" 'BEGIN { printf "%.1f", off - on }')
	awk -v erle="$erle" 'BEGIN { exit !(erle >= 20) }' \
		|| fail "[echo] the echo fell by $erle dB ($echo_off_db -> $echo_on_db dBFS), not 20"
	echo "    [echo] ERLE $erle dB ($echo_off_db -> $echo_on_db dBFS at X);" \
		"AEC3 on Y: $(json_number "$echo_stats" echoFrames) frames," \
		"$(json_number "$echo_stats" echoMeanUS) us per 20 ms frame" \
		"(max $(json_number "$echo_stats" echoMaxUS) us), render" \
		"$(json_number "$echo_stats" renderMeanUS) us per 10 ms frame, its own ERLE" \
		"$(json_number "$echo_stats" erleDB) dB, delay $(json_number "$echo_stats" echoDelayMS) ms"
	near_hz=1000
	near_amplitude=0.1
	echo_round double "tone:$near_hz:$near_amplitude"
	near_db=$(tone_level "$echo_file" "$near_hz" --min-level "$(awk -v a="$near_amplitude" \
		'BEGIN { printf "%.1f", 20 * log(a / sqrt(2)) / log(10) - 6 }')")
	double_echo_db=$(tone_level "$echo_file" "$tone_hz" --max-level "$(awk -v off="$echo_off_db" \
		'BEGIN { printf "%.1f", off - 15 }')")
	echo "    [echo] double talk: Y's own ${near_hz} Hz tone reached X at $near_db dBFS" \
		"(sent at $(awk -v a="$near_amplitude" \
			'BEGIN { printf "%.1f", 20 * log(a / sqrt(2)) / log(10) }') dBFS)," \
		"the echo at $double_echo_db dBFS"
	echo "==> [voice] echo cancellation passed"
fi

echo "==> [voice] SDL devices: C captures through the disk driver, D plays through it"
mic_file="$work_dir/mic.f32"
speaker_file="$work_dir/speaker.f32"
# Longer than C can talk, so the capture never runs out of tone.
"$check_bin" --write-tone "$mic_file" --freq "$tone_hz" --seconds "$((talk_seconds + 30))" \
	--amplitude "$tone_amplitude" >/dev/null
export SDL_AUDIO_DRIVER=disk SDL_AUDIO_DISK_INPUT_FILE="$mic_file"
start_client c "voice-c-$run_tag"
unset SDL_AUDIO_DISK_INPUT_FILE
export SDL_AUDIO_DISK_OUTPUT_FILE="$speaker_file"
start_client d "voice-d-$run_tag"
unset SDL_AUDIO_DRIVER SDL_AUDIO_DISK_OUTPUT_FILE
expect_connected c
expect_connected d
user_c=$(connected_user_id c)
user_d=$(connected_user_id d)
expect_ok c voice-source device
expect_ok c voice-gate open
expect_ok d voice-sink device
talk c d "$user_c" "$user_d"
# The disk driver writes its file while the playback device is open; leaving closes it.
expect_ok d voice-leave
# The disk driver writes the playback device's format: F32 stereo at 48 kHz.
"$check_bin" "$speaker_file" --channels 2 --freq "$tone_hz" --tolerance 5 \
	--min-seconds "$min_tone_seconds" --amplitude "$tone_amplitude" ||
	fail "[device] voice-check rejected D's playback"
# The disk driver paces capture by its own clock, so only the delivery is checked.
check_counters device false
# #36: SIGTERM stops a client whose SDL audio is open (C's capture device, in voice again)
# within seconds and with code 0, its stdin still open. D, out of voice, sees C come and go.
participants_out="^\\{\"event\":\"voice_participants\",\"serverID\":[0-9]+,"
participants_out+="\"roomID\":$room_id,\"recipientJoined\":false,"
d_start=$(wc -l <"$work_dir/d.out")
join_voice c
expect_event d "${participants_out}.*\"userID\":$user_c," "$d_start" \
	"D never listed C in the room's voice again"
d_start=$(wc -l <"$work_dir/d.out")
terminate_client c 10
expect_event d "${participants_out}\"participants\":(\\[\\]|null)\\}$" "$d_start" \
	"D still lists C in the room's voice after SIGTERM"
echo "    C exited with code 0 on SIGTERM with SDL audio open"
stop_client d
echo "==> [voice] SDL devices passed"

if [[ "$run_faults" == 1 ]]; then
	echo "==> [voice] faults: E sends the tone, F receives it through ${fault_loss} loss and" \
		"0-${fault_jitter_ms} ms jitter (seed $fault_seed)"
	start_client e "voice-e-$run_tag"
	client_bin=$faults_client_bin
	export HAYCHAT_TEST_VOICE_LOSS=$fault_loss HAYCHAT_TEST_VOICE_JITTER_MS=$fault_jitter_ms
	export HAYCHAT_TEST_VOICE_SEED=$fault_seed
	start_client f "voice-f-$run_tag"
	unset HAYCHAT_TEST_VOICE_LOSS HAYCHAT_TEST_VOICE_JITTER_MS HAYCHAT_TEST_VOICE_SEED
	client_bin=$plain_client_bin
	expect_connected e
	expect_connected f
	user_e=$(connected_user_id e)
	user_f=$(connected_user_id f)
	fault_sink_file="$work_dir/f.f32"
	expect_ok e voice-source "tone:$tone_hz:$tone_amplitude"
	expect_ok e voice-gate open
	expect_ok f voice-sink "file:$fault_sink_file"
	saved_talk_seconds=$talk_seconds
	talk_seconds=$fault_talk_seconds
	talk e f "$user_e" "$user_f"
	talk_seconds=$saved_talk_seconds
	expect_ok f voice-flush
	"$check_bin" "$fault_sink_file" --freq "$tone_hz" --tolerance 5 \
		--min-seconds "$((fault_talk_seconds - 1))" --amplitude "$tone_amplitude" ||
		fail "[faults] voice-check rejected F's recording"
	check_fault_counters
	expect_ok f voice-leave
	stop_client e
	stop_client f
	echo "==> [voice] faults passed"

	echo "==> [voice] delay given back: I (device) and K (file) hear J's open microphone, which" \
		"stalls once"
	words_file="$work_dir/words.f32"
	device_file="$work_dir/heard-device.f32"
	file_file="$work_dir/heard-file.f32"
	# The stall, 3 s after the first frame, is in a pause: concealing it would fade a word out. The
	# periods of 2 s that follow end in words too. In step with them (0.8 and 1.2 s) every frame
	# would go in a pause by itself, and a client that takes one from a word would pass.
	"$check_bin" --write-noisy-tone "$words_file" --freq "$tone_hz" --seconds 60 \
		--amplitude "$tone_amplitude" --noise-db -50 --burst 0.8 --gap 0.8 >/dev/null
	client_bin=$faults_client_bin
	export HAYCHAT_TEST_VOICE_PERIOD=100
	HAYCHAT_TEST_VOICE_STALL_MS=140 start_client k "voice-k-$run_tag"
	# SDL's disk driver sleeps whole milliseconds for each buffer: 21 for the usual 1024 samples
	# (21.3 ms), so it plays a little too fast and takes the delay back by itself. 960 are 20 ms.
	# It never makes up for a sleep that took longer, so it plays 1 to 3 % too slowly, and I's delay
	# grows by 10 to 30 ms a second: I may have enough for the stall and wait for no frame.
	export SDL_AUDIO_DRIVER=disk SDL_AUDIO_DISK_OUTPUT_FILE="$device_file"
	export SDL_AUDIO_DEVICE_SAMPLE_FRAMES=960
	HAYCHAT_TEST_VOICE_STALL_MS=100 start_client i "voice-i-$run_tag"
	unset HAYCHAT_TEST_VOICE_PERIOD SDL_AUDIO_DRIVER SDL_AUDIO_DISK_OUTPUT_FILE
	unset SDL_AUDIO_DEVICE_SAMPLE_FRAMES
	client_bin=$plain_client_bin
	start_client j "voice-j-$run_tag"
	expect_connected i
	expect_connected k
	expect_connected j
	user_j=$(connected_user_id j)
	expect_ok i voice-sink device
	expect_ok k voice-sink "file:$file_file"
	expect_ok j voice-source "file:$words_file"
	expect_ok j voice-gate open
	join_voice i
	join_voice k
	start=$(wc -l <"$work_dir/k.out")
	join_voice j
	expect_event k "${speaking_prefix}\"userID\":$user_j,\"speaking\":true,\"self\":false\\}$" \
		"$start" "never heard j speaking"
	# The stall comes 3 s after J's first frame, and its period does not count: the delay was
	# needed in it. After each later one a frame may go, in the next pause, so one every 3.2 s. K
	# has 120 to 160 ms after the stall and gives back two to four frames in 13 s: the rest it
	# needs. A client that goes on has given six by the time the delay at the end is measured.
	mean_delay_over k j 1.5
	delay_before=$mean_delay
	moved_before=$delay_moved
	sleep 2.5
	mean_delay_over k j 1
	delay_stalled=$mean_delay
	moved_stalled=$delay_moved
	sleep 16.5
	mean_delay_over k j 1.5
	delay_after=$mean_delay
	moved_after=$delay_moved
	expect_ok i voice-stats
	device_stats=$last_result
	expect_ok k voice-flush
	expect_ok i voice-leave
	expect_ok k voice-leave
	expect_ok j voice-leave
	echo "    [delay] $delay_before ms before the stall, $delay_stalled ms after it," \
		"$delay_after ms at the end (counted: $moved_before, $moved_stalled and $moved_after ms);" \
		"$(json_number "$delay_stats" held) frames waited for," \
		"$(json_number "$delay_stats" givenBack) given back, on the device" \
		"$(json_number "$device_stats" held) and $(json_number "$device_stats" givenBack)"
	check_given_back "$delay_stats"
	check_given_back "$device_stats"
	# A client that does not wait for a pause takes a frame from a word for certain only when it
	# gives three, so one of the two recordings has to have that many. K has only two when a busy
	# machine makes it need the third, but I's delay grows by itself.
	given_most=$(json_number "$delay_stats" givenBack)
	given_device=$(json_number "$device_stats" givenBack)
	((given_most >= given_device)) || given_most=$given_device
	((given_most >= 3)) || fail "[delay] neither gave three frames back: $delay_stats $device_stats"
	# Only the file sink plays by the engine's own clock, so only there the delay moves by what is
	# counted and nothing else.
	awk -v before="$delay_before" -v stalled="$delay_stalled" -v after="$delay_after" \
		-v moved_before="$moved_before" -v moved_stalled="$moved_stalled" \
		-v moved_after="$moved_after" 'BEGIN {
			grown = (stalled - before) - (moved_stalled - moved_before)
			fallen = (after - stalled) - (moved_after - moved_stalled)
			exit !(grown > -10 && grown < 10 && fallen > -10 && fallen < 10)
		}' || fail "[delay] the delay did not move by 20 ms for each frame waited for or given back"
	# A frame may go only while each one has 20 ms more than the buffer's depth asks for, so that
	# much always stays, unless J's frames come later. A client that gives back more has to wait
	# for frames again, but not until several seconds after this: its delay shows it, held does not.
	delay_needed=$((20 * $(json_number "$delay_stats" depth)))
	awk -v after="$delay_after" -v needed="$delay_needed" -v later="$sent_later" \
		'BEGIN { exit !(after + 20 * later > needed - 10) }' ||
		fail "[delay] $delay_after ms at the end: more was given back than the $delay_needed ms" \
			"that the jitter buffer needs"
	for heard in "$device_file 2" "$file_file 1"; do
		read -r heard_file heard_channels <<<"$heard"
		"$check_bin" "$heard_file" --channels "$heard_channels" --freq "$tone_hz" \
			--tolerance 5 --min-seconds 0.7 --amplitude "$tone_amplitude" \
			--bursts 5 --burst 0.8 --min-floor -60 --max-floor -50 ||
			fail "[delay] voice-check rejected what was heard ($heard_file)"
	done
	stop_client i
	stop_client k
	stop_client j
	echo "==> [voice] delay given back passed"
fi

echo "==> [voice] one session per user: G and H, one identity, two device IDs"
start_client g "voice-g-$run_tag"
expect_connected g
user_g=$(connected_user_id g)
# loadConfig saved G's profile, device ID included, before G connected. H gets a copy of it:
# the same identity key and, until it is changed here, the same device ID.
copy_profile g h
h_config="$work_dir/profile-h/haychat/config.json"
g_device=$(grep -oE '"device_id":"[0-9a-f]{32}"' "$work_dir/profile-g/haychat/config.json") ||
	fail "[session] G's config.json has no device_id"
h_device_id=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
[[ "$h_device_id" =~ ^[0-9a-f]{32}$ ]] || fail "[session] could not make a device ID"
[[ "$g_device" != "\"device_id\":\"$h_device_id\"" ]] || fail "[session] the IDs collided"
sed -i -E "s/\"device_id\":\"[0-9a-f]{32}\"/\"device_id\":\"$h_device_id\"/" "$h_config"
grep -qF "\"device_id\":\"$h_device_id\"" "$h_config" ||
	fail "[session] could not change the copy's device_id"
echo "    copied G's profile for H and gave the copy its own device_id"
start_client h "voice-g-$run_tag" h
expect_connected h
user_h=$(connected_user_id h)
[[ "$user_h" == "$user_g" ]] || fail "[session] H is user $user_h, expected G's user $user_g"
join_voice g
g_start=$(wc -l <"$work_dir/g.out")
h_start=$(wc -l <"$work_dir/h.out")
join_voice h
takeover_reason="joined voice on another device"
voice_left_line="^\\{\"event\":\"voice_left\",\"serverID\":[0-9]+,\"roomID\":$room_id,"
voice_left_line+="\"reason\":\"$takeover_reason\"\\}$"
expect_event g "$voice_left_line" "$g_start" "G was not told that another device took voice"
# Idle with no room to re-join, and the reason the voice bar shows.
idle_line="^\\{\"event\":\"voice_status\",.*\"status\":\"idle\",\"wantRoomID\":0,"
idle_line+="\"error\":\"$takeover_reason\","
expect_event g "$idle_line" "$g_start" "G did not go idle without a re-join"
# One participant object, the shared user, joined on H and not on G.
only_user="\"participants\":\\[\\{\"userID\":$user_g,[^{}]*\\}\\]\\}$"
expect_event h "${participants_acked}${only_user}" "$h_start" \
	"H's list does not name the user exactly once"
participants_elsewhere="^\\{\"event\":\"voice_participants\",\"serverID\":[0-9]+,"
participants_elsewhere+="\"roomID\":$room_id,\"recipientJoined\":false,"
expect_event g "${participants_elsewhere}${only_user}" "$g_start" \
	"G's list does not name the user exactly once, joined on the other device"
if tail -n "+$((g_start + 1))" "$work_dir/g.out" | grep -qF '"status":"joining"'; then
	fail "[session] G tried to join voice again after the takeover"
fi
expect_ok h voice-leave
stop_client g
stop_client h
echo "==> [voice] one session per user passed"

# voice_key_line CLIENT KIND USER_ID EPOCH START: waits for a voice_key event of KIND about
# USER_ID at EPOCH (any epoch when EPOCH is empty) and echoes it.
voice_key_line() {
	local client=$1 kind=$2 user=$3 epoch=$4 start=$5 pattern
	pattern="^\\{\"event\":\"voice_key\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	pattern+="\"kind\":\"$kind\",\"userID\":$user,\"epoch\":${epoch:-[0-9]+},"
	expect_event "$client" "$pattern" "$start" "no voice_key $kind for user $user"
}

# opened_frames CLIENT: the client's voice-stats framesOpened, after checking that nothing it
# received failed its tag.
opened_frames() {
	local client=$1 opened bad
	expect_ok "$client" voice-stats >/dev/null
	opened=$(json_number "$last_result" framesOpened)
	bad=$(json_number "$last_result" dropBadTag)
	((bad == 0)) || fail "[encrypted] client $client had $bad frames fail their tag"
	[[ "$last_result" == *'"e2ee":{"encrypted":true,'* ]] ||
		fail "[encrypted] client $client's voice-stats do not say encrypted: $last_result"
	echo "    [encrypted] $client: opened $opened," \
		"no key $(json_number "$last_result" dropNoKey)," \
		"unknown key ID $(json_number "$last_result" dropUnknownKeyID)," \
		"keys accepted $(json_number "$last_result" keysAccepted)" >&2
	printf '%s\n' "$opened"
}

# room_log_at CLIENT VERSION START: waits for CLIENT's verified log of the encrypted room at
# VERSION.
room_log_at() {
	local pattern="^\\{\"event\":\"room_log\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	pattern+="\"status\":\"verified\",\"logVersion\":$2,"
	expect_event "$1" "$pattern" "$3" "the encrypted room's log never verified at version $2"
}

if [[ "$run_encrypted" == 1 ]]; then
	echo "==> [voice] encrypted: EA, EB and EC in an encrypted room's voice"
	start_client ea "voice-ea-$run_tag"
	start_client eb "voice-eb-$run_tag"
	start_client ec "voice-ec-$run_tag"
	expect_connected ea
	expect_connected eb
	expect_connected ec
	user_ea=$(connected_user_id ea)
	user_eb=$(connected_user_id eb)
	user_ec=$(connected_user_id ec)
	make_admin "voice-ea-$run_tag"
	reconnect_client ea
	for client in ea eb ec; do
		expect_ok "$client" wait room_list 5000
	done
	for user in "$user_eb" "$user_ec"; do
		start=$(wc -l <"$work_dir/ea.out")
		expect_ok ea user-keys "$user"
		expect_event ea "^\\{\"event\":\"user_keys\",.*\"userID\":$user," "$start" \
			"EA got no keys for user $user"
	done
	start=$(wc -l <"$work_dir/ea.out")
	expect_ok ea room-create "both,admin-invite,encrypted,managers=none" "voice-e2ee-$run_tag"
	created_line="^\\{\"event\":\"room_created\",.*\"name\":\"voice-e2ee-$run_tag\""
	created=$(wait_for_match ea "$created_line" "$start") ||
		fail "[encrypted] EA never got room_created"
	[[ "$created" =~ \"roomID\":([0-9]+) ]] || fail "[encrypted] no roomID in: $created"
	e2ee_room=${BASH_REMATCH[1]}
	room_log_at ea 1 "$start"
	bstart=$(wc -l <"$work_dir/eb.out")
	expect_ok ea room-add "$e2ee_room" "$user_eb"
	room_log_at ea 2 "$start"
	room_log_at eb 2 "$bstart"
	cstart=$(wc -l <"$work_dir/ec.out")
	expect_ok ea room-add "$e2ee_room" "$user_ec"
	room_log_at ea 3 "$start"
	room_log_at eb 3 "$bstart"
	room_log_at ec 3 "$cstart"

	eb_sink="$work_dir/eb.f32"
	ec_sink="$work_dir/ec.f32"
	expect_ok ea voice-source "tone:$tone_hz:$tone_amplitude"
	expect_ok ea voice-gate open
	expect_ok eb voice-sink "file:$eb_sink"
	expect_ok ec voice-sink "file:$ec_sink"
	declare -A key_start=()
	for client in eb ec ea; do
		key_start[$client]=$(wc -l <"$work_dir/$client.out")
		join_voice "$client" "$e2ee_room"
		expect_event "$client" "^\\{\"event\":\"voice_status\",.*\"encrypted\":true," \
			"${key_start[$client]}" "voice_status does not say encrypted"
	done
	# Each hears both others' keys at epoch 3.
	voice_key_line ea accepted "$user_eb" 3 "${key_start[ea]}"
	voice_key_line ea accepted "$user_ec" 3 "${key_start[ea]}"
	voice_key_line eb accepted "$user_ea" 3 "${key_start[eb]}"
	voice_key_line eb accepted "$user_ec" 3 "${key_start[eb]}"
	voice_key_line ec accepted "$user_ea" 3 "${key_start[ec]}"
	voice_key_line ec accepted "$user_eb" 3 "${key_start[ec]}"
	speaking="^\\{\"event\":\"voice_speaking\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	speaking+="\"userID\":$user_ea,\"speaking\":true,\"self\":false\\}$"
	expect_event eb "$speaking" "${key_start[eb]}" "EB never heard EA speaking"
	expect_event ec "$speaking" "${key_start[ec]}" "EC never heard EA speaking"
	sleep "$talk_seconds"
	opened_eb=$(opened_frames eb)
	opened_ec=$(opened_frames ec)
	expect_ratio "[encrypted] EB's frames opened for ${talk_seconds} s" "$opened_eb" \
		"$((talk_seconds * 50))" 80
	expect_ratio "[encrypted] EC's frames opened for ${talk_seconds} s" "$opened_ec" \
		"$((talk_seconds * 50))" 80

	echo "==> [voice] encrypted: EA removes EC; EA and EB rotate to the new epoch"
	astart=$(wc -l <"$work_dir/ea.out")
	bstart=$(wc -l <"$work_dir/eb.out")
	cstart=$(wc -l <"$work_dir/ec.out")
	expect_ok ea room-remove "$e2ee_room" "$user_ec"
	removed="^\\{\"event\":\"voice_left\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	removed+="\"reason\":\"removed from the room\"\\}$"
	expect_event ec "$removed" "$cstart" "EC was not evicted from voice"
	voice_key_line ea accepted "$user_eb" 4 "$astart"
	voice_key_line eb accepted "$user_ea" 4 "$bstart"
	expect_ok ec voice-flush
	"$check_bin" "$ec_sink" --freq "$tone_hz" --tolerance 5 --min-seconds "$min_tone_seconds" \
		--amplitude "$tone_amplitude" || fail "[encrypted] voice-check rejected EC's recording"
	before=$(opened_frames eb)
	sleep "$talk_seconds"
	after=$(opened_frames eb)
	expect_ratio "[encrypted] EB's frames opened after the removal" "$((after - before))" \
		"$((talk_seconds * 50))" 80

	echo "==> [voice] encrypted: a timed rotation every 5 s on EA"
	astart=$(wc -l <"$work_dir/ea.out")
	bstart=$(wc -l <"$work_dir/eb.out")
	expect_ok ea voice-key-rotate 5
	timed="^\\{\"event\":\"voice_key\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	timed+="\"kind\":\"sent\",\"userID\":$user_ea,\"epoch\":4,\"generation\":([0-9]+),"
	timed+="\"rotation\":\"timer\","
	line=$(wait_for_match ea "$timed" "$astart") || fail "[encrypted] EA never rotated on time"
	echo "    ea< $line"
	[[ "$line" =~ \"generation\":([0-9]+) ]] || fail "[encrypted] no generation in: $line"
	timed_generation=${BASH_REMATCH[1]}
	accepted="^\\{\"event\":\"voice_key\",\"serverID\":[0-9]+,\"roomID\":$e2ee_room,"
	accepted+="\"kind\":\"accepted\",\"userID\":$user_ea,\"epoch\":4,"
	accepted+="\"generation\":$timed_generation,"
	expect_event eb "$accepted" "$bstart" "EB never accepted EA's timed rotation"
	before=$(opened_frames eb)
	sleep "$talk_seconds"
	after=$(opened_frames eb)
	expect_ratio "[encrypted] EB's frames opened across timed rotations" "$((after - before))" \
		"$((talk_seconds * 50))" 80
	expect_ok ea voice-leave
	expect_ok eb voice-flush
	"$check_bin" "$eb_sink" --freq "$tone_hz" --tolerance 5 \
		--min-seconds "$min_tone_seconds" --amplitude "$tone_amplitude" ||
		fail "[encrypted] voice-check rejected EB's recording"
	expect_ok eb voice-leave
	stop_client ea
	stop_client eb
	stop_client ec
	echo "==> [voice] encrypted passed"
fi

echo "==> [voice] passed"
