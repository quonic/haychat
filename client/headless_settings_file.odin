package client

// Headless settings files (#68; docs/testing-harness.md "Settings Files"): settings-export and
// settings-import do what Settings → General's buttons do (settings_file_state.odin). The import
// asks nothing: it prints the lines the window would show, and takes new servers and names only
// with the words that stand for the two boxes.

HeadlessSettingsExportJSON :: struct {
	ok:      bool,
	cmd:     string,
	path:    string,
	servers: int,
}

HeadlessSettingsImportJSON :: struct {
	ok:           bool,
	cmd:          string,
	path:         string,
	changes:      []string,
	names:        []string, // done only when namesTaken
	namesTaken:   bool,
	newServers:   []string, // added only when serversAdded
	serversAdded: bool,
	skipped:      []string,
}

headlessCommandSettingsExport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	path := command.args[0]
	problem := settingsFileExport(state.config, State_profileDir(state), path)
	if len(problem) > 0 {
		headlessWriteError(harness, command.name, problem)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessSettingsExportJSON {
			ok = true,
			cmd = command.name,
			path = path,
			servers = len(state.config.servers),
		},
	)
}

headlessCommandSettingsImport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	path := command.args[0]
	options: SettingsFileOptions
	for word in command.args[1:command.argCount] {
		switch word {
		case "add-servers":
			options += {.AddServers}
		case "take-names":
			options += {.TakeNames}
		case:
			headlessWriteError(harness, command.name, "expected add-servers or take-names")
			return
		}
	}
	data, problem := settingsFileRead(path)
	defer delete(data)
	summary: SettingsFileSummary
	defer SettingsFileSummary_deinit(&summary)
	if len(problem) == 0 {
		summary, problem = State_importSettings(&harness.state, data, options)
	}
	if len(problem) > 0 {
		headlessWriteError(harness, command.name, problem)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessSettingsImportJSON {
			ok = true,
			cmd = command.name,
			path = path,
			changes = summary[.Changes][:],
			names = summary[.Names][:],
			namesTaken = .TakeNames in options && len(summary[.Names]) > 0,
			newServers = summary[.NewServers][:],
			serversAdded = .AddServers in options && len(summary[.NewServers]) > 0,
			skipped = summary[.Skipped][:],
		},
	)
}
