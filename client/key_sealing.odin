package client

import "../common"
import "base:runtime"
import "core:crypto"
import "core:crypto/mlkem"
import "core:sync"
import "core:thread"

// Sealing a chain or a voice key for the devices in a room (protocol 55, #86,
// docs/plan/2026-12-24-multi-device.md, section 7.1).
//
// It costs time for each wrap, and a room can have 500 devices, while the interface has 16 ms for a
// frame. So above KEY_SEAL_INLINE_WRAPS_MAX wraps it is done on a thread that ends with it. The job
// has copies of everything it reads. Its result is taken by State_keySealsTick, on the thread of
// the interface, and compared with what is known then: whoever asked for it may have moved on.

KEY_SEAL_INLINE_WRAPS_MAX :: 100
// How often the interface looks for a result while a job runs.
KEY_SEAL_POLL_MS :: 5

KeySealChain :: struct {
	fields:   common.RoomKeyAADFields,
	chainKey: common.ChainKey, // Of position 0
}

KeySealVoice :: struct {
	fields:      common.VoiceKeyAADFields,
	voiceKey:    common.VoiceKey,
	rotation:    VoiceKeyRotation,
	createdAtMS: i64,
	removals:    int, // State_roomLogKnownRemovals when it was made
}

KeySealTask :: union {
	KeySealChain,
	KeySealVoice,
}

// On the heap, because the thread points to it. KeySealJob_free wipes it.
KeySealJob :: struct {
	serverID, roomID: int,
	task:             KeySealTask,
	signingKey:       common.MessageSigningKey,
	recipients:       []RoomKeyRecipient, // Owned
	// The recipients' ML-KEM keys, when a thread reads them: those of the pins may go meanwhile.
	kemKeys:          []mlkem.Encapsulation_Key,
	// The result. envelope is owned.
	envelope:         []u8,
	length:           int,
	err:              common.E2EEError,
	thread:           ^thread.Thread,
	isDone:           bool, // Atomic. Only the thread sets it
}

KeySealJob_free :: proc(job: ^KeySealJob) {
	delete(job.recipients)
	delete(job.kemKeys)
	e2eeEnvelopeBufferFree(job.envelope)
	crypto.zero_explicit(job, size_of(job^))
	free(job)
}

// Seals task for recipients (copied) and hands the result to State_keySealed, before it returns or
// later. signingKey is copied too.
State_sealKey :: proc(
	state: ^State,
	serverID, roomID: int,
	task: KeySealTask,
	recipients: []RoomKeyRecipient,
	signingKey: common.MessageSigningKey,
) {
	plaintextSize := common.SENDER_KEY_DISTRIBUTION_SIZE
	if _, isVoice := task.(KeySealVoice); isVoice {
		plaintextSize = common.VOICE_KEY_PLAINTEXT_SIZE
	}
	job := new(KeySealJob)
	job^ = {
		serverID   = serverID,
		roomID     = roomID,
		task       = task,
		signingKey = signingKey,
		recipients = make([]RoomKeyRecipient, len(recipients)),
		envelope   = e2eeEnvelopeBufferMake(len(recipients), plaintextSize),
	}
	copy(job.recipients, recipients)
	if len(recipients) > KEY_SEAL_INLINE_WRAPS_MAX {
		job.kemKeys = make([]mlkem.Encapsulation_Key, len(recipients))
		for &recipient, index in job.recipients {
			job.kemKeys[index] = recipient.kemPublicKey^
			recipient.kemPublicKey = &job.kemKeys[index]
		}
		job.thread = thread.create_and_start_with_data(job, KeySealJob_thread, context)
		if job.thread != nil {
			append(&state.keySeals, job)
			return
		}
	}
	KeySealJob_run(job)
	State_keySealed(state, job)
}

// Takes the results that are there. The frame loop and the harness call it (State_e2eeTick).
State_keySealsTick :: proc(state: ^State) {
	for index := 0; index < len(state.keySeals); {
		job := state.keySeals[index]
		if !sync.atomic_load(&job.isDone) {
			index += 1
			continue
		}
		ordered_remove(&state.keySeals, index)
		KeySealJob_join(job)
		State_keySealed(state, job)
	}
}

// Waits for the threads and drops what they made.
State_keySealsDeinit :: proc(state: ^State) {
	for job in state.keySeals {
		KeySealJob_join(job)
		KeySealJob_free(job)
	}
	delete(state.keySeals)
	state.keySeals = nil
}

@(private = "file")
State_keySealed :: proc(state: ^State, job: ^KeySealJob) {
	switch _ in job.task {
	case KeySealChain:
		State_roomChainsDistributionSealed(state, job)
	case KeySealVoice:
		State_voiceE2EEKeySealed(state, job)
	}
	KeySealJob_free(job)
}

@(private = "file")
KeySealJob_join :: proc(job: ^KeySealJob) {
	thread.join(job.thread)
	thread.destroy(job.thread)
	job.thread = nil
}

@(private = "file")
KeySealJob_thread :: proc(data: rawptr) {
	job := cast(^KeySealJob)data
	common.setThreadName("hc-seal")
	// See ClientNetworkWorker_run.
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	KeySealJob_run(job)
	sync.atomic_store(&job.isDone, true)
}

@(private = "file")
KeySealJob_run :: proc(job: ^KeySealJob) {
	recipients := make([]common.EnvelopeRecipient, len(job.recipients))
	defer delete(recipients)
	for recipient, index in job.recipients {
		recipients[index] = recipient.wrapFor
	}
	switch task in job.task {
	case KeySealChain:
		job.length, job.err = common.sealSenderKeyDistribution(
			task.fields,
			0,
			task.chainKey,
			recipients,
			job.signingKey,
			job.envelope,
		)
	case KeySealVoice:
		job.length, job.err = common.sealVoiceKey(
			task.fields,
			task.voiceKey,
			recipients,
			job.signingKey,
			job.envelope,
		)
	}
}
