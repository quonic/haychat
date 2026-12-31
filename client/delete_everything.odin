package client

import "../common"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

// What a computer that was removed from the account offers (#86 MD6, docs/plan/
// 2026-12-24-multi-device.md, 12.2): Delete everything on this computer, and Keep my messages for
// reading (kept_messages.odin). HayChat never deletes anything because a server says so, or by
// itself. The offer goes by the account's own signed lists, and the user confirms it.
//
// What is deleted, and how, is in delete_profile.odin. Here everything that has a file of the
// profile open is stopped first, which Windows asks for, and the client goes on without an account:
// it writes nothing any more, and shows only how the deletion went (view_delete_everything.odin).

DeleteEverything :: struct {
	// Owned; "" until it is confirmed.
	profileDir: string,
	job:        ^DeleteEverythingJob,
	deletion:   ProfileDeletion,
	// What HayChat leaves to the user: files outside the profile with the account's key. From when
	// the question was opened, since the profile that names them is gone afterwards. Owned.
	files:      [dynamic]string,
	oldConfig:  string, // Owned; "" for none
	closes:     bool, // Close HayChat
	contentH:   f32,
	// Tests: the files are deleted before State_deleteEverything returns.
	unthreaded: bool,
}

DELETE_EVERYTHING_REFUSED_TEXT ::
	"Your account's computers do not say that this one was removed, so nothing was deleted."

@(private = "file")
DeleteEverythingJob :: struct {
	thread:     ^thread.Thread,
	profileDir: string, // Borrowed
	deletion:   ProfileDeletion,
	done:       bool, // Atomic
	wake:       NetworkWorkerEventQueuedProc,
	wakeData:   rawptr,
}

DeleteEverything_deinit :: proc(everything: ^DeleteEverything) {
	if everything.job != nil {
		_ = DeleteEverything_take(everything)
	}
	ProfileDeletion_deinit(&everything.deletion)
	DeleteEverything_forgetFiles(everything)
	delete(everything.files)
	delete(everything.profileDir)
	everything^ = {}
}

@(private = "file")
DeleteEverything_forgetFiles :: proc(everything: ^DeleteEverything) {
	for file in everything.files {
		delete(file)
	}
	clear(&everything.files)
	delete(everything.oldConfig)
	everything.oldConfig = ""
}

// Whether the account's signed lists say that this computer was removed and that the account goes
// on elsewhere. A removed computer that is the last one can be added again (Returnable), and may
// have the only copy of the account's key.
State_wasRemoved :: proc(state: ^State) -> bool {
	if State_ownDeviceStanding(state) != .Removed {
		return false
	}
	// The account key's own entry is removed when the account gets its passphrase. An old copy that
	// still goes by it is not a computer that somebody removed.
	if state.ownDevices.choosing && State_accountKeyWasLeft(state) {
		return false
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	return len(State_activeDevices(state, &buffer)) > 0
}

State_canDeleteEverything :: proc(state: ^State) -> bool {
	return(
		State_wasRemoved(state) &&
		State_keepsProfile(state) &&
		len(State_profileDir(state)) > 0 &&
		!State_isDeleted(state) \
	)
}

// Whether the user had everything deleted. There is no account any more.
State_isDeleted :: proc(state: ^State) -> bool {
	return len(state.everything.profileDir) > 0
}

// Opens the question.
State_askDeleteEverything :: proc(state: ^State) {
	if !State_canDeleteEverything(state) {
		return
	}
	State_openDevices(state)
	State_devicesShowPage(state, .Delete)
	State_findFilesWithKey(state)
}

@(private = "file")
State_findFilesWithKey :: proc(state: ^State) {
	everything := &state.everything
	DeleteEverything_forgetFiles(everything)
	#reverse for backup in state.config.key_backups {
		append(&everything.files, strings.clone(backup.path))
	}
	when ODIN_OS != .Windows {
		// A client that finds no config.json takes this one (loadConfig).
		path := getLegacyLinuxConfigPath()
		defer delete(path)
		current := getConfigPath()
		defer delete(current)
		if state.persistConfig && path != current && os.exists(path) {
			everything.oldConfig = strings.clone(path)
		}
	}
}

// Begins the deletion that the user has confirmed. problem says why nothing was deleted, and is ""
// when it runs (State_pollDeleteEverything). Static.
State_deleteEverything :: proc(state: ^State) -> (problem: string) {
	if !State_canDeleteEverything(state) {
		return DELETE_EVERYTHING_REFUSED_TEXT
	}
	profileDir := strings.clone(State_profileDir(state))
	State_findFilesWithKey(state)
	if err := profileDeleteBegin(profileDir, state.config.public_key); err != nil {
		fmt.println("[Error] The deletion could not be begun in", profileDir, err)
		delete(profileDir)
		return "HayChat cannot write to its folder, so nothing was deleted."
	}
	KeptMessages_close(&state.kept)
	State_disconnectAll(state)
	State_messageCacheStop(state)
	if state.linkHandoffWatch {
		removeLinkInstanceFile()
		state.linkHandoffWatch = false
	}
	everything := state.everything
	state.everything = {}
	everything.profileDir = profileDir
	messageCacheDir := state.messageCacheDir
	State_replaceProfile(state, Config{}, "")
	delete(messageCacheDir)
	state.messageCacheDir = ""
	// Nothing is written any more, whatever happens in the window.
	state.persistConfig = false
	state.persistDevices = false
	state.everything = everything
	State_startDeletion(state)
	return ""
}

// Try again.
State_deleteEverythingAgain :: proc(state: ^State) {
	if State_isDeleted(state) && state.everything.job == nil && state.everything.deletion.failed {
		State_startDeletion(state)
	}
}

@(private = "file")
State_startDeletion :: proc(state: ^State) {
	job := new(DeleteEverythingJob)
	job.profileDir = state.everything.profileDir
	job.wake = state.networkWake
	job.wakeData = state.networkWakeData
	state.everything.job = job
	if !state.everything.unthreaded {
		job.thread = thread.create_and_start_with_data(job, deleteEverythingRun, context)
	}
	if job.thread == nil {
		// No thread to be had: the window waits instead.
		job.deletion = profileDelete(job.profileDir)
		sync.atomic_store(&job.done, true)
	}
}

@(private = "file")
deleteEverythingRun :: proc(data: rawptr) {
	job := (^DeleteEverythingJob)(data)
	common.setThreadName("hc-delete")
	// As in ClientNetworkWorker_run: a thread started with an explicit context leaves its temp
	// allocator to us.
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(
			(^runtime.Default_Temp_Allocator)(context.temp_allocator.data),
		)
	}
	job.deletion = profileDelete(job.profileDir)
	wake, wakeData := job.wake, job.wakeData
	sync.atomic_store(&job.done, true)
	// The UI thread joins this one before it frees the job, so waking it last is safe.
	if wake != nil {
		wake(wakeData)
	}
}

// Takes what the job came to, and waits for that if it is still running.
@(private = "file")
DeleteEverything_take :: proc(everything: ^DeleteEverything) -> bool {
	job := everything.job
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
	}
	ProfileDeletion_deinit(&everything.deletion)
	everything.deletion = job.deletion
	everything.job = nil
	free(job)
	return true
}

// Whether something changed. With wait it comes back when the deletion is done.
State_pollDeleteEverything :: proc(state: ^State, wait := false) -> bool {
	job := state.everything.job
	if job == nil || (!wait && !sync.atomic_load(&job.done)) {
		return false
	}
	return DeleteEverything_take(&state.everything)
}
