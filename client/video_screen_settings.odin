package client

// Screen sharing settings (#89 design 8.3, #210): the client-local config keys
// video_screen_resolution and video_screen_fps, and the per-server portal restore token. Read
// them through Config_videoScreenSettings, which validates them and fills in the defaults, so
// a config written before screen sharing, a hand-edited one or a Config literal behave alike.
// The server's caps (ServerVideoBitrate, VideoSettings) always win over them.

import "core:strings"

VideoScreenResolution :: enum {
	// At most 1280x720.
	P720,
	// At most 1920x1080 (the default).
	P1080,
	// The monitor's or window's own size (still within the server's caps).
	Native,
}

VIDEO_SCREEN_RESOLUTION_DEFAULT :: VideoScreenResolution.P1080
VIDEO_SCREEN_FPS_DEFAULT :: 15
VIDEO_SCREEN_FPS_CHOICES :: [3]int{5, 15, 30}
// A portal restore token longer than this, or with anything but printable ASCII, is not used.
VIDEO_SCREEN_RESTORE_TOKEN_MAX :: 256

VideoScreenSettings :: struct {
	resolution: VideoScreenResolution,
	fps:        int,
}

VIDEO_SCREEN_DEFAULT_SETTINGS :: VideoScreenSettings {
	resolution = VIDEO_SCREEN_RESOLUTION_DEFAULT,
	fps        = VIDEO_SCREEN_FPS_DEFAULT,
}

// The config value of a resolution.
videoScreenResolutionName :: proc(resolution: VideoScreenResolution) -> string {
	switch resolution {
	case .P720:
		return "720p"
	case .P1080:
		return "1080p"
	case .Native:
		return "native"
	}
	return "1080p"
}

videoScreenResolutionParse :: proc(text: string) -> (VideoScreenResolution, bool) {
	switch text {
	case "720p":
		return .P720, true
	case "1080p":
		return .P1080, true
	case "native":
		return .Native, true
	}
	return VIDEO_SCREEN_RESOLUTION_DEFAULT, false
}

// The largest picture a resolution sends (VideoSenderConfig.maxWidth/maxHeight); 0 is no
// limit of the client's own.
videoScreenResolutionLimits :: proc(
	resolution: VideoScreenResolution,
) -> (
	maxWidth, maxHeight: int,
) {
	switch resolution {
	case .P720:
		return 1280, 720
	case .P1080:
		return 1920, 1080
	case .Native:
		return 0, 0
	}
	return 1920, 1080
}

videoScreenFpsIsValid :: proc(fps: int) -> bool {
	for choice in VIDEO_SCREEN_FPS_CHOICES {
		if fps == choice {
			return true
		}
	}
	return false
}

// The screen sharing settings, validated: an unknown resolution or frame rate is the default.
Config_videoScreenSettings :: proc(config: Config) -> VideoScreenSettings {
	settings := VIDEO_SCREEN_DEFAULT_SETTINGS
	if resolution, ok := videoScreenResolutionParse(config.video_screen_resolution); ok {
		settings.resolution = resolution
	}
	if fps, ok := config.video_screen_fps.?; ok && videoScreenFpsIsValid(fps) {
		settings.fps = fps
	}
	return settings
}

// Stores the settings, a value equal to its default as unset (so a later change of a default
// reaches users who never chose). An invalid frame rate is stored as the default.
Config_setVideoScreenSettings :: proc(config: ^Config, settings: VideoScreenSettings) {
	delete(config.video_screen_resolution)
	config.video_screen_resolution = ""
	if settings.resolution != VIDEO_SCREEN_RESOLUTION_DEFAULT {
		name := videoScreenResolutionName(settings.resolution)
		config.video_screen_resolution = strings.clone(name)
	}
	config.video_screen_fps = nil
	if videoScreenFpsIsValid(settings.fps) && settings.fps != VIDEO_SCREEN_FPS_DEFAULT {
		config.video_screen_fps = settings.fps
	}
}

videoScreenRestoreTokenIsValid :: proc(token: string) -> bool {
	if len(token) == 0 || len(token) > VIDEO_SCREEN_RESTORE_TOKEN_MAX {
		return false
	}
	for character in transmute([]u8)token {
		if character < 0x21 || character > 0x7e {
			return false
		}
	}
	return true
}

// The restore token to pass to the next screen share on server (borrowed); empty when there is
// none or the stored one is not a plausible token.
Server_videoScreenRestoreToken :: proc(server: Server) -> string {
	token := server.video_screen_restore_token
	return videoScreenRestoreTokenIsValid(token) ? token : ""
}

// Replaces server's restore token with a clone of token (an invalid or empty token clears
// it). Returns whether the stored value changed, so the caller knows to save the config.
Server_setVideoScreenRestoreToken :: proc(server: ^Server, token: string) -> bool {
	clean := videoScreenRestoreTokenIsValid(token) ? token : ""
	if server.video_screen_restore_token == clean {
		return false
	}
	delete(server.video_screen_restore_token)
	server.video_screen_restore_token = strings.clone(clean) if len(clean) > 0 else ""
	return true
}
