package client

// Screen sharing's platform-neutral parts (#210): the screen:* specs, the screen settings
// config keys and the per-server restore token.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
testVideoParseScreenSpecs :: proc(t: ^testing.T) {
	spec, ok := videoParseSourceSpec("screen:portal")
	assert(ok && spec.kind == .ScreenPortal, "expected the portal spec")
	assert(
		spec.fps == VIDEO_SCREEN_FPS_DEFAULT,
		fmt.tprintf("want the default rate, got %d", spec.fps),
	)
	spec, ok = videoParseSourceSpec("screen:portal@30")
	assert(ok && spec.kind == .ScreenPortal && spec.fps == 30, "expected the portal at 30 fps")
	spec, ok = videoParseSourceSpec("screen:x11")
	assert(
		ok && spec.kind == .ScreenX11 && spec.display == -1,
		"expected X11 on the primary display",
	)
	spec, ok = videoParseSourceSpec("screen:x11:1@5")
	assert(
		ok && spec.kind == .ScreenX11 && spec.display == 1 && spec.fps == 5,
		fmt.tprintf("expected X11 display 1 at 5 fps, got %v", spec),
	)
	for text in ([?]string {
			"screen",
			"screen:",
			"screen:wayland",
			"screen:portal:1",
			"screen:x11:",
			"screen:x11:-1",
			"screen:x11:one",
			"screen:x11:64",
			"screen:portal@0",
			"screen:portal@121",
			"screen:x11@",
		}) {
		_, badOK := videoParseSourceSpec(text)
		assert(!badOK, fmt.tprintf("expected %q to be refused", text))
	}
}

@(test)
testVideoScreenPickMonitor :: proc(t: ^testing.T) {
	monitors := [?]VideoScreenMonitor {
		{index = 0, x = 0, width = 1920, height = 1080},
		{index = 1, x = 1920, width = 2560, height = 1440, primary = true},
	}
	monitor, ok := videoScreenPickMonitor(monitors[:], -1)
	assert(ok && monitor.index == 1, "expected the primary display by default")
	monitor, ok = videoScreenPickMonitor(monitors[:], 0)
	assert(ok && monitor.index == 0, "expected display 0 by index")
	_, ok = videoScreenPickMonitor(monitors[:], 2)
	assert(!ok, "expected a missing index refused")
	monitor, ok = videoScreenPickMonitor(monitors[:1], -1)
	assert(ok && monitor.index == 0, "expected the first display without a primary one")
	_, ok = videoScreenPickMonitor(nil, -1)
	assert(!ok, "expected no display from an empty list")
}

@(test)
testVideoScreenConfigKeysDefaultAndValidate :: proc(t: ^testing.T) {
	config: Config
	settings := Config_videoScreenSettings(config)
	assert(
		settings == VIDEO_SCREEN_DEFAULT_SETTINGS,
		fmt.tprintf("want the defaults, got %v", settings),
	)
	assert(settings.resolution == .P1080 && settings.fps == 15, "1080p at 15 fps by default")

	data := `{"video_screen_resolution": "4k", "video_screen_fps": 7}`
	err := json.unmarshal(transmute([]u8)data, &config)
	defer Config_deinit(&config)
	assert(err == nil, fmt.tprintf("expected the config to load, got %v", err))
	settings = Config_videoScreenSettings(config)
	assert(
		settings == VIDEO_SCREEN_DEFAULT_SETTINGS,
		fmt.tprintf("unknown values are the defaults, got %v", settings),
	)

	names := [VideoScreenResolution]string {
		.P720   = "720p",
		.P1080  = "1080p",
		.Native = "native",
	}
	for name, resolution in names {
		parsed, ok := videoScreenResolutionParse(name)
		assert(ok && parsed == resolution, fmt.tprintf("expected %q to parse", name))
		assert(videoScreenResolutionName(resolution) == name, "names round trip")
	}
	width, height := videoScreenResolutionLimits(.P720)
	assert(width == 1280 && height == 720, "720p caps at 1280x720")
	width, height = videoScreenResolutionLimits(.P1080)
	assert(width == 1920 && height == 1080, "1080p caps at 1920x1080")
	width, height = videoScreenResolutionLimits(.Native)
	assert(width == 0 && height == 0, "native sets no cap of its own")
	for fps in ([?]int{5, 15, 30}) {
		assert(videoScreenFpsIsValid(fps), fmt.tprintf("expected %d fps allowed", fps))
	}
	for fps in ([?]int{0, 1, 10, 60}) {
		assert(!videoScreenFpsIsValid(fps), fmt.tprintf("expected %d fps refused", fps))
	}
}

@(test)
testVideoScreenConfigKeysRoundTripAndStoreDefaultsAsUnset :: proc(t: ^testing.T) {
	config: Config
	defer Config_deinit(&config)
	Config_setVideoScreenSettings(&config, VIDEO_SCREEN_DEFAULT_SETTINGS)
	defaultJSON, defaultErr := json.marshal(config)
	defer delete(defaultJSON)
	assert(defaultErr == nil, "expected the default config to marshal")
	assert(
		!strings.contains(string(defaultJSON), "video_screen"),
		fmt.tprintf("expected no screen keys for the defaults, got %s", string(defaultJSON)),
	)

	chosen := VideoScreenSettings{resolution = .Native, fps = 30}
	Config_setVideoScreenSettings(&config, chosen)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(strings.contains(string(data), `"video_screen_resolution":"native"`), string(data))
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	assert(Config_videoScreenSettings(loaded) == chosen, "the chosen settings come back")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(Config_videoScreenSettings(clone) == chosen, "the clone keeps them")

	// An invalid frame rate is stored as the default; the default resolution as unset.
	Config_setVideoScreenSettings(&config, {resolution = .P1080, fps = 12})
	assert(config.video_screen_resolution == "" && config.video_screen_fps == nil, "defaults unset")
}

@(test)
testVideoScreenRestoreTokenIsKeptPerServer :: proc(t: ^testing.T) {
	config: Config
	defer Config_deinit(&config)
	append(&config.servers, Server{id = 1, name = strings.clone("one")})
	append(&config.servers, Server{id = 2, name = strings.clone("two")})
	server := &config.servers[0]
	assert(Server_videoScreenRestoreToken(server^) == "", "no token at first")
	assert(Server_setVideoScreenRestoreToken(server, "3f2c-77aa-token"), "a new token is a change")
	assert(!Server_setVideoScreenRestoreToken(server, "3f2c-77aa-token"), "the same token is not")
	assert(Server_videoScreenRestoreToken(config.servers[0]) == "3f2c-77aa-token", "the token")
	assert(Server_videoScreenRestoreToken(config.servers[1]) == "", "the other server keeps none")

	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(data), `"video_screen_restore_token":"3f2c-77aa-token"`),
		string(data),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	assert(json.unmarshal(data, &loaded) == nil, "expected the config to load")
	assert(Server_videoScreenRestoreToken(loaded.servers[0]) == "3f2c-77aa-token", "it round trips")
	clone := Server_clone(loaded.servers[0])
	defer Server_deinit(&clone)
	assert(Server_videoScreenRestoreToken(clone) == "3f2c-77aa-token", "the clone keeps it")

	// A share that handed out no token (or an invalid one) clears it: the old one is used up.
	assert(Server_setVideoScreenRestoreToken(server, ""), "clearing is a change")
	assert(server.video_screen_restore_token == "", "cleared")
	_ = Server_setVideoScreenRestoreToken(server, "has a space")
	assert(server.video_screen_restore_token == "", "an implausible token is not kept")
	server.video_screen_restore_token = strings.clone("bad\ttoken")
	assert(Server_videoScreenRestoreToken(server^) == "", "a hand-edited bad token is not used")
	long := strings.repeat("a", VIDEO_SCREEN_RESTORE_TOKEN_MAX + 1, context.temp_allocator)
	assert(!videoScreenRestoreTokenIsValid(long), "an overlong token is refused")
}
