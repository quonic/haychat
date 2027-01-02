package server

import "../common"
import "core:fmt"
import "pg"

// The video settings row (protocol 36, migration 20, video design 4.1, V4, V20; the sound of a
// shared screen with protocol 61 and migration 39, #226). The router
// loads it once at startup and keeps it in memory (MainRouterState.video.settings); an admin's
// ClientAdminSetVideoSettings writes the whole row with DATABASE_SET_VIDEO_SETTINGS_SQL, which
// checks the admin in the statement. A change made with SQL applies at the next start (V20).

// The settings columns, in VideoSettings order.
DATABASE_VIDEO_SETTINGS_COLUMN_COUNT :: 15

DATABASE_VIDEO_SETTINGS_COLUMNS_SQL ::
	"video_camera_enabled, video_screen_enabled, video_max_streams_per_room, " +
	"video_max_streams_per_server, video_max_total_kbps, video_camera_max_kbps, " +
	"video_camera_max_width, video_camera_max_height, video_camera_max_fps, " +
	"video_screen_max_kbps, video_screen_max_width, video_screen_max_height, " +
	"video_screen_max_fps, video_screen_sound_enabled, video_screen_sound_max_kbps"

// The startup load: zero rows or one, the columns in VideoSettings order as text.
DATABASE_LOAD_VIDEO_SETTINGS_SQL ::
	"SELECT video_camera_enabled::text, video_screen_enabled::text, " +
	"video_max_streams_per_room::text, video_max_streams_per_server::text, " +
	"video_max_total_kbps::text, video_camera_max_kbps::text, video_camera_max_width::text, " +
	"video_camera_max_height::text, video_camera_max_fps::text, video_screen_max_kbps::text, " +
	"video_screen_max_width::text, video_screen_max_height::text, " +
	"video_screen_max_fps::text, video_screen_sound_enabled::text, " +
	"video_screen_sound_max_kbps::text FROM server_settings WHERE id = 1"

// $1 the requester, $2..$16 the settings in VideoSettings order. Admins only: the check is in
// the statement (DATABASE_ACTOR_IS_ADMIN_SQL), like the registration mode's. It writes the whole
// row (inserting it if it is missing) only when something differs, and the table's CHECK
// constraints hold every bound. One row: allowed, changed, then the row after the statement in
// VideoSettings order (NULL columns when there is no row and the requester is not an admin).
DATABASE_SET_VIDEO_SETTINGS_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_IS_ADMIN_SQL + " AS ok), " +
	"wanted AS (SELECT $2::boolean AS video_camera_enabled, " +
	"$3::boolean AS video_screen_enabled, $4::integer AS video_max_streams_per_room, " +
	"$5::integer AS video_max_streams_per_server, $6::integer AS video_max_total_kbps, " +
	"$7::integer AS video_camera_max_kbps, $8::integer AS video_camera_max_width, " +
	"$9::integer AS video_camera_max_height, $10::integer AS video_camera_max_fps, " +
	"$11::integer AS video_screen_max_kbps, $12::integer AS video_screen_max_width, " +
	"$13::integer AS video_screen_max_height, $14::integer AS video_screen_max_fps, " +
	"$15::boolean AS video_screen_sound_enabled, " +
	"$16::integer AS video_screen_sound_max_kbps), " +
	"updated AS (INSERT INTO server_settings (id, " + DATABASE_VIDEO_SETTINGS_COLUMNS_SQL +
	") SELECT 1, w.* FROM wanted w, actor a WHERE a.ok " +
	"ON CONFLICT (id) DO UPDATE SET " +
	"video_camera_enabled = EXCLUDED.video_camera_enabled, " +
	"video_screen_enabled = EXCLUDED.video_screen_enabled, " +
	"video_max_streams_per_room = EXCLUDED.video_max_streams_per_room, " +
	"video_max_streams_per_server = EXCLUDED.video_max_streams_per_server, " +
	"video_max_total_kbps = EXCLUDED.video_max_total_kbps, " +
	"video_camera_max_kbps = EXCLUDED.video_camera_max_kbps, " +
	"video_camera_max_width = EXCLUDED.video_camera_max_width, " +
	"video_camera_max_height = EXCLUDED.video_camera_max_height, " +
	"video_camera_max_fps = EXCLUDED.video_camera_max_fps, " +
	"video_screen_max_kbps = EXCLUDED.video_screen_max_kbps, " +
	"video_screen_max_width = EXCLUDED.video_screen_max_width, " +
	"video_screen_max_height = EXCLUDED.video_screen_max_height, " +
	"video_screen_max_fps = EXCLUDED.video_screen_max_fps, " +
	"video_screen_sound_enabled = EXCLUDED.video_screen_sound_enabled, " +
	"video_screen_sound_max_kbps = EXCLUDED.video_screen_sound_max_kbps " +
	"WHERE (server_settings.video_camera_enabled, server_settings.video_screen_enabled, " +
	"server_settings.video_max_streams_per_room, server_settings.video_max_streams_per_server, " +
	"server_settings.video_max_total_kbps, server_settings.video_camera_max_kbps, " +
	"server_settings.video_camera_max_width, server_settings.video_camera_max_height, " +
	"server_settings.video_camera_max_fps, server_settings.video_screen_max_kbps, " +
	"server_settings.video_screen_max_width, server_settings.video_screen_max_height, " +
	"server_settings.video_screen_max_fps, server_settings.video_screen_sound_enabled, " +
	"server_settings.video_screen_sound_max_kbps) " +
	"IS DISTINCT FROM (EXCLUDED.video_camera_enabled, " +
	"EXCLUDED.video_screen_enabled, EXCLUDED.video_max_streams_per_room, " +
	"EXCLUDED.video_max_streams_per_server, EXCLUDED.video_max_total_kbps, " +
	"EXCLUDED.video_camera_max_kbps, EXCLUDED.video_camera_max_width, " +
	"EXCLUDED.video_camera_max_height, EXCLUDED.video_camera_max_fps, " +
	"EXCLUDED.video_screen_max_kbps, EXCLUDED.video_screen_max_width, " +
	"EXCLUDED.video_screen_max_height, EXCLUDED.video_screen_max_fps, " +
	"EXCLUDED.video_screen_sound_enabled, EXCLUDED.video_screen_sound_max_kbps) " +
	"RETURNING " + DATABASE_VIDEO_SETTINGS_COLUMNS_SQL + "), " +
	// The statement's snapshot does not see its own write, so the row after it is the updated
	// one when there is one and the stored one (unchanged) otherwise.
	"after AS (SELECT * FROM updated UNION ALL SELECT " + DATABASE_VIDEO_SETTINGS_COLUMNS_SQL +
	" FROM server_settings WHERE id = 1 AND NOT EXISTS (SELECT 1 FROM updated)) " +
	"SELECT a.ok::text, EXISTS (SELECT 1 FROM updated)::text, " +
	"r.video_camera_enabled::text, r.video_screen_enabled::text, " +
	"r.video_max_streams_per_room::text, r.video_max_streams_per_server::text, " +
	"r.video_max_total_kbps::text, r.video_camera_max_kbps::text, " +
	"r.video_camera_max_width::text, r.video_camera_max_height::text, " +
	"r.video_camera_max_fps::text, r.video_screen_max_kbps::text, " +
	"r.video_screen_max_width::text, r.video_screen_max_height::text, " +
	"r.video_screen_max_fps::text, r.video_screen_sound_enabled::text, " +
	"r.video_screen_sound_max_kbps::text FROM actor a LEFT JOIN after r ON true"

// Reads VideoSettings from DATABASE_VIDEO_SETTINGS_COLUMN_COUNT columns starting at first. found
// is false when the row is missing (NULL columns); settings are then V12's defaults.
databaseGetVideoSettings :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	settings: common.VideoSettings,
	found: bool,
) {
	if pg.get_is_null(result, row, first) {
		return common.VIDEO_SETTINGS_DEFAULT, false
	}
	value :: proc(result: pg.Result, row, column: i32) -> int {
		return databaseGetIntOrZero(result, row, column)
	}
	settings = common.VideoSettings {
		cameraEnabled       = databaseGetBool(result, row, first),
		screenEnabled       = databaseGetBool(result, row, first + 1),
		maxStreamsPerRoom   = value(result, row, first + 2),
		maxStreamsPerServer = value(result, row, first + 3),
		maxTotalKbps        = value(result, row, first + 4),
		camera              = common.VideoKindLimits {
			maxKbps = value(result, row, first + 5),
			maxWidth = value(result, row, first + 6),
			maxHeight = value(result, row, first + 7),
			maxFps = value(result, row, first + 8),
		},
		screen              = common.VideoKindLimits {
			maxKbps = value(result, row, first + 9),
			maxWidth = value(result, row, first + 10),
			maxHeight = value(result, row, first + 11),
			maxFps = value(result, row, first + 12),
		},
		screenSoundEnabled  = databaseGetBool(result, row, first + 13),
		screenSoundMaxKbps  = value(result, row, first + 14),
	}
	return settings, true
}

databaseExecuteVideoSettings :: proc(
	conn: pg.Conn,
	request: common.DatabaseVideoSettingsRequest,
) -> common.DatabaseQueryResponse {
	if !request.set {
		result := databaseExec(conn, DATABASE_LOAD_VIDEO_SETTINGS_SQL)
		if result == nil {
			return databaseConnectionError(conn)
		}
		defer pg.clear(result)
		if pg.result_status(result) != .Tuples_OK {
			return databaseResultError(&result)
		}
		loaded := common.DatabaseVideoSettingsResult {
			allowed  = true,
			settings = common.VIDEO_SETTINGS_DEFAULT,
		}
		if pg.n_tuples(result) == 1 {
			loaded.settings, loaded.found = databaseGetVideoSettings(result, 0, 0)
		}
		return databaseSuccess(loaded)
	}

	settings := request.settings
	texts := [DATABASE_VIDEO_SETTINGS_COLUMN_COUNT + 1]cstring {
		databaseIntParam(request.actorUserId),
		fmt.caprintf("%v", settings.cameraEnabled),
		fmt.caprintf("%v", settings.screenEnabled),
		databaseIntParam(settings.maxStreamsPerRoom),
		databaseIntParam(settings.maxStreamsPerServer),
		databaseIntParam(settings.maxTotalKbps),
		databaseIntParam(settings.camera.maxKbps),
		databaseIntParam(settings.camera.maxWidth),
		databaseIntParam(settings.camera.maxHeight),
		databaseIntParam(settings.camera.maxFps),
		databaseIntParam(settings.screen.maxKbps),
		databaseIntParam(settings.screen.maxWidth),
		databaseIntParam(settings.screen.maxHeight),
		databaseIntParam(settings.screen.maxFps),
		fmt.caprintf("%v", settings.screenSoundEnabled),
		databaseIntParam(settings.screenSoundMaxKbps),
	}
	defer for text in texts {
		delete(text)
	}
	params: [DATABASE_VIDEO_SETTINGS_COLUMN_COUNT + 1][^]byte
	for text, index in texts {
		params[index] = transmute([^]byte)text
	}
	result := databaseExecParams(conn, DATABASE_SET_VIDEO_SETTINGS_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	stored := common.DatabaseVideoSettingsResult {
		allowed = databaseGetBool(result, 0, 0),
		changed = databaseGetBool(result, 0, 1),
	}
	stored.settings, stored.found = databaseGetVideoSettings(result, 0, 2)
	return databaseSuccess(stored)
}
