package client

// Settings files (#68) in the running client: the buttons at the end of Settings → General, and
// what the harness's settings-export and settings-import share with them. settings_file.odin has
// the file and what an import does to a config.
//
// An import is read and checked at once, and then waits in SettingsFileForm for Import. It keeps
// the file's bytes and the lines that are on screen: Import applies the bytes to the config as it
// is by then, and shows the new lines instead when they are no longer the same.

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import SDL "vendor:sdl3"

SETTINGS_FILE_CHANGED_NOTICE ::
	"Something has changed meanwhile. This is what importing the file does now."

SettingsFileForm :: struct {
	// An import waits for the confirmation, about these.
	confirming: bool,
	data:       []u8, // owned: the file
	summary:    SettingsFileSummary, // owned: what the confirmation shows
	options:    SettingsFileOptions,
	notice:     string, // owned: what was done last
	error:      string, // owned: or why it was not
}

SettingsFileForm_deinit :: proc(form: ^SettingsFileForm) {
	delete(form.data)
	SettingsFileSummary_deinit(&form.summary)
	delete(form.notice)
	delete(form.error)
	form^ = {}
}

// Says one of the two at the section, or nothing.
@(private = "file")
State_settingsFileSay :: proc(state: ^State, notice, error: string) {
	form := &state.settingsFile
	delete(form.notice)
	delete(form.error)
	form.notice = strings.clone(notice)
	form.error = strings.clone(error)
	if len(notice) > 0 || len(error) > 0 {
		state.settings.scroll = .End
	}
}

// Whether the section is on screen. The first run does not have it: a key backup brings the
// account and its servers there, and settings come after.
State_settingsFileShown :: proc(state: ^State) -> bool {
	return(
		state.settingsOpen &&
		state.settings.tab == .General &&
		!State_needsFirstRunSetup(state.config) \
	)
}

// ── Export ───────────────────────────────────────────────────────

// "haychat-settings-2026-12-24.json", temp-allocated.
settingsFileSuggestedName :: proc(now: time.Time) -> string {
	year, month, day := time.date(now)
	return fmt.tprintf("haychat-settings-%04d-%02d-%02d.json", year, int(month), day)
}

// Export settings…: asks where to save. window is nil in tests.
State_requestSettingsExport :: proc(state: ^State, window: ^SDL.Window) {
	dialogs := State_fileDialogs(state)
	if path, ok := FileDialogQueue_takeNextSavePath(dialogs); ok {
		defer delete(path)
		State_settingsExportTo(state, path)
		return
	}
	name := settingsFileSuggestedName(time.now())
	reason := fileDialogShowSave(dialogs, window, {}, name, .SaveSettings)
	State_settingsFileSay(state, "", reason)
}

State_settingsExportTo :: proc(state: ^State, path: string) {
	problem := settingsFileExport(state.config, State_profileDir(state), path)
	State_settingsFileSay(state, len(problem) > 0 ? "" : fmt.tprintf("Saved to %s", path), problem)
}

// ── Import ───────────────────────────────────────────────────────

// Import settings…: the answer goes to State_settingsFileChoose. window is nil in tests.
State_requestSettingsFile :: proc(state: ^State, window: ^SDL.Window) {
	reason := fileDialogShowOpen(State_fileDialogs(state), window, {}, .OpenSettings)
	State_settingsFileSay(state, "", reason)
}

// A file was picked, or dropped on the window: shows what importing it does.
State_settingsFileChoose :: proc(state: ^State, path: string) {
	form := &state.settingsFile
	State_settingsImportCancel(state)
	State_settingsFileSay(state, "", "")
	data, problem := settingsFileRead(path)
	if len(problem) == 0 {
		form.summary, problem = State_settingsImportPreview(state, data)
	}
	if len(problem) > 0 {
		delete(data)
		State_settingsFileSay(state, "", problem)
		return
	}
	form.data = data
	form.confirming = true
	state.settings.scroll = .Top
}

// What importing data would do now. summary is owned by the caller, problem is temp-allocated.
@(private = "file")
State_settingsImportPreview :: proc(
	state: ^State,
	data: []u8,
) -> (
	summary: SettingsFileSummary,
	problem: string,
) {
	file: SettingsFile
	ignored: SettingsFileIgnored
	file, ignored, problem = settingsFileParse(data)
	if len(problem) > 0 {
		return
	}
	config := Config_clone(state.config)
	defer Config_deinit(&config)
	return settingsFileApply(&config, file, ignored, {}, state)
}

// Imports data: the config file first, in one write, and only then the running client, as if each
// setting had been changed on its own screen. summary (the caller's) says what changed; with a
// problem (temp-allocated or static) nothing did.
State_importSettings :: proc(
	state: ^State,
	data: []u8,
	options: SettingsFileOptions,
) -> (
	summary: SettingsFileSummary,
	problem: string,
) {
	file: SettingsFile
	ignored: SettingsFileIgnored
	file, ignored, problem = settingsFileParse(data)
	if len(problem) > 0 {
		return
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	summary, problem = settingsFileApply(&next, file, ignored, options, state)
	if len(problem) > 0 {
		return
	}
	if state.persistConfig && !saveConfig(next) {
		SettingsFileSummary_deinit(&summary)
		return {}, "The settings could not be saved. Nothing was changed."
	}

	// Before the config changes: it compares the engine's settings with the config's.
	State_applyVoiceSettings(state, Config_voiceSettings(next), persist = false)
	voiceServerID := state.voice.serverID
	users: []ServerUserVoice
	if server, ok := State_serverConfig(state, voiceServerID); ok {
		users = slice.clone(server.user_voice[:], context.temp_allocator)
	}
	// The same call on the same values as on next, so it cannot fail here.
	again, _ := settingsFileApply(&state.config, file, ignored, options)
	SettingsFileSummary_deinit(&again)

	if server, ok := State_serverConfig(state, voiceServerID); ok && state.voice.engine != nil {
		// Also those who lost their entry, since they are back at the default.
		for user in users {
			volume, muted := Server_userVoice(server^, user.user_id)
			_ = VoiceEngine_setSpeakerControl(
				state.voice.engine,
				u32(user.user_id),
				volume,
				muted,
			)
		}
		State_voiceApplyUserVoice(state, state.voice.engine, voiceServerID)
	}
	if (.TakeNames in options && len(summary[.Names]) > 0) ||
	   (.AddServers in options && len(summary[.NewServers]) > 0) {
		State_reconfigureNetwork(state)
	}
	if .TakeNames in options {
		// The form still has the old name, and Save would bring it back.
		State_settingsReloadName(state)
	}
	return
}

// A box of the confirmation was clicked.
State_settingsImportToggle :: proc(state: ^State, option: SettingsFileOption) {
	state.settingsFile.options ~= {option}
}

// Cancel. Also forgets what the last export or import said.
State_settingsImportCancel :: proc(state: ^State) {
	SettingsFileForm_deinit(&state.settingsFile)
	state.settings.scroll = .End // back to the buttons it came from
}

// Import: does what the confirmation shows, or shows what it would do now when that is something
// else, because the settings changed meanwhile.
State_settingsImportConfirm :: proc(state: ^State) {
	form := &state.settingsFile
	if !form.confirming || !SettingsFileSummary_doesAnything(form.summary, form.options) {
		return
	}
	summary, problem := State_settingsImportPreview(state, form.data)
	if len(problem) == 0 && !SettingsFileSummary_equal(summary, form.summary) {
		SettingsFileSummary_deinit(&form.summary)
		form.summary = summary
		form.options = {}
		State_settingsFileSay(state, SETTINGS_FILE_CHANGED_NOTICE, "")
		state.settings.scroll = .Top
		return
	}
	SettingsFileSummary_deinit(&summary)
	if len(problem) == 0 {
		summary, problem = State_importSettings(state, form.data, form.options)
		SettingsFileSummary_deinit(&summary)
	}
	State_settingsImportCancel(state)
	State_settingsFileSay(state, len(problem) > 0 ? "" : "The settings are imported.", problem)
}

// A settings file dialog closed, or automation picked a file for the section on screen.
State_settingsFileDialogAnswered :: proc(state: ^State, answer: ^FileDialogAnswer) {
	if !State_settingsFileShown(state) {
		return
	}
	if len(answer.error) > 0 {
		reason := fmt.tprintf("The file dialog could not open: %s", answer.error)
		State_settingsFileSay(state, "", reason)
		return
	}
	if len(answer.paths) == 0 {
		return // cancelled
	}
	if answer.kind == .SaveSettings {
		State_settingsExportTo(state, answer.paths[0])
	} else {
		State_settingsFileChoose(state, answer.paths[0])
	}
}
