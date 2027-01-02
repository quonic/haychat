package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Runs the video settings statements (database_video.odin, migration 20) against a real
// PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql).

databaseVideoTestRun :: proc(
	conn: pg.Conn,
	request: common.DatabaseVideoSettingsRequest,
) -> common.DatabaseVideoSettingsResult {
	response := databaseExecuteRequest(conn, request)
	defer delete(response.message)
	result, ok := response.result.(common.DatabaseVideoSettingsResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the video settings statement to run: %s", response.message),
	)
	return result
}

// The load of a migrated database is V12's defaults; only an admin writes, and the statement
// writes and returns the whole row, saying whether it changed; the CHECK constraints hold every
// bound of design 4.1.
@(test)
testVideoSettingsStatementsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "video_settings")
	admin := databaseAdminTestUser(conn, "video-admin")
	databaseAdminTestGrant(conn, admin)
	bob := databaseAdminTestUser(conn, "video-bob")

	loaded := databaseVideoTestRun(conn, {})
	assert(
		loaded.allowed && loaded.found && loaded.settings == common.VIDEO_SETTINGS_DEFAULT,
		fmt.tprintf("expected the migrated row to hold V12's defaults, got %v", loaded),
	)

	wanted := common.VIDEO_SETTINGS_DEFAULT
	wanted.cameraEnabled = false
	wanted.maxStreamsPerRoom = 0
	wanted.maxTotalKbps = 0
	wanted.screen = common.VideoKindLimits {
		maxKbps   = 50_000,
		maxWidth  = 3840,
		maxHeight = 2160,
		maxFps    = 60,
	}
	wanted.screenSoundEnabled = false
	wanted.screenSoundMaxKbps = common.VIDEO_SETTINGS_SOUND_KBPS_MAX
	refused := databaseVideoTestRun(conn, {set = true, actorUserId = bob, settings = wanted})
	assert(
		!refused.allowed && !refused.changed,
		fmt.tprintf("expected a non-admin refused in the statement, got %v", refused),
	)
	assert(
		databaseVideoTestRun(conn, {}).settings == common.VIDEO_SETTINGS_DEFAULT,
		"expected a refused write to change nothing",
	)
	stored := databaseVideoTestRun(conn, {set = true, actorUserId = admin, settings = wanted})
	assert(
		stored.allowed && stored.changed && stored.found && stored.settings == wanted,
		fmt.tprintf("expected the admin's row written and returned, got %v", stored),
	)
	// Each of the sound's two alone is a change too.
	for change in 0 ..< 2 {
		if change == 0 {
			wanted.screenSoundEnabled = true
		} else {
			wanted.screenSoundMaxKbps = common.VIDEO_SETTINGS_SOUND_KBPS_MIN
		}
		one := databaseVideoTestRun(conn, {set = true, actorUserId = admin, settings = wanted})
		assert(
			one.changed && one.settings == wanted,
			fmt.tprintf("expected the sound's setting %d stored, got %v", change, one),
		)
	}
	again := databaseVideoTestRun(conn, {set = true, actorUserId = admin, settings = wanted})
	assert(
		again.allowed && !again.changed && again.settings == wanted,
		fmt.tprintf("expected the same settings kept, got %v", again),
	)
	assert(
		databaseVideoTestRun(conn, {}).settings == wanted &&
		databaseAdminTestValue(conn, "SELECT registration_mode::text FROM server_settings") ==
			"1",
		"expected the load to read the row and the registration mode untouched",
	)

	// The row is written whole even when it was missing.
	databaseDefaultRoomTestExec(conn, "drop the row", "DELETE FROM server_settings")
	missing := databaseVideoTestRun(conn, {})
	assert(
		!missing.found && missing.settings == common.VIDEO_SETTINGS_DEFAULT,
		"expected a missing row to load as the defaults",
	)
	refusedMissing := databaseVideoTestRun(conn, {set = true, actorUserId = bob, settings = wanted})
	assert(
		!refusedMissing.allowed && !refusedMissing.found,
		"expected nothing returned to a non-admin without a row",
	)
	created := databaseVideoTestRun(conn, {set = true, actorUserId = admin, settings = wanted})
	assert(
		created.changed && created.found && created.settings == wanted,
		"expected a missing row inserted",
	)

	// Every bound is a CHECK constraint, so SQL cannot store what the router would refuse.
	violations := [?]string {
		"video_max_streams_per_room = -1",
		"video_max_streams_per_room = 1001",
		"video_max_streams_per_server = 1001",
		"video_max_total_kbps = -1",
		"video_max_total_kbps = 10000001",
		"video_camera_max_kbps = 99",
		"video_screen_max_kbps = 50001",
		"video_camera_max_width = 159",
		"video_screen_max_width = 3841",
		"video_camera_max_height = 119",
		"video_screen_max_height = 2161",
		"video_camera_max_fps = 0",
		"video_screen_max_fps = 61",
		"video_screen_sound_max_kbps = 63",
		"video_screen_sound_max_kbps = 257",
	}
	for violation in violations {
		databaseDefaultRoomTestExec(conn, "savepoint", "SAVEPOINT video_check")
		err := databaseMigrationExec(
			conn,
			"violate a video bound",
			fmt.tprintf("UPDATE server_settings SET %s", violation),
		)
		defer delete(err)
		assert(
			strings.contains(err, "server_settings_video_"),
			fmt.tprintf("expected %q refused by a video CHECK, got %q", violation, err),
		)
		databaseDefaultRoomTestExec(conn, "rollback", "ROLLBACK TO SAVEPOINT video_check")
	}
	edges := [?]string {
		"video_max_streams_per_room = 0, video_max_streams_per_server = 1000",
		"video_max_total_kbps = 10000000",
		"video_screen_sound_max_kbps = 64",
		"video_screen_sound_max_kbps = 256",
		"video_camera_max_kbps = 100, video_camera_max_width = 160, " +
		"video_camera_max_height = 120, video_camera_max_fps = 1",
	}
	for edge in edges {
		databaseDefaultRoomTestExec(
			conn,
			"store a bound",
			fmt.tprintf("UPDATE server_settings SET %s", edge),
		)
	}
}

// Migration 20 from version 19 with rows: the settings row gains the video columns at V12's
// defaults, the registration mode is kept, and nothing else changes.
@(test)
testVideoSettingsMigrationUpgradesVersion19AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "video_settings_v19")
	_ = schema

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:19])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 19 schema",
		DATABASE_MIGRATION_TEST_SIGNED_ROWS_SQL +
		"; UPDATE server_settings SET registration_mode = 3",
	)
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:20])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 19, version = 20},
		fmt.tprintf("expected only migration 20 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:20])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL) == kept,
		"expected every account, room and membership intact",
	)
	row := databaseMigrationTestValue(
		conn,
		"SELECT concat_ws(',', registration_mode, video_camera_enabled, video_screen_enabled, " +
		"video_max_streams_per_room, video_max_streams_per_server, video_max_total_kbps, " +
		"video_camera_max_kbps, video_camera_max_width, video_camera_max_height, " +
		"video_camera_max_fps, video_screen_max_kbps, video_screen_max_width, " +
		"video_screen_max_height, video_screen_max_fps) FROM server_settings",
	)
	assert(
		row == "3,t,t,10,32,100000,1500,1280,720,30,3000,1920,1080,30",
		fmt.tprintf("expected V12's defaults beside the kept mode, got %s", row),
	)
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	response := databaseExecuteRequest(conn, common.DatabaseVideoSettingsRequest{})
	defer delete(response.message)
	loaded, ok := response.result.(common.DatabaseVideoSettingsResult)
	assert(
		response.success && ok && loaded.found && loaded.settings == common.VIDEO_SETTINGS_DEFAULT,
		"expected the migrated row to load as VIDEO_SETTINGS_DEFAULT",
	)
}

@(test)
testVideoSettingsMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[19]
	assert(
		migration.version == 20 && migration.name == "video settings",
		fmt.tprintf("expected migration 20 to be video settings, got %v", migration),
	)
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN"),
		"expected migration 20 to drop no table or column",
	)
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "server settings video columns") &&
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "server settings video checks"),
		"expected schema validation to require migration 20's checks",
	)
	// The migration's defaults and bounds are the ones common/video_protocol.odin holds.
	defaults := common.VIDEO_SETTINGS_DEFAULT
	column :: proc(name: string, value: int) -> string {
		return fmt.tprintf("%s INTEGER NOT NULL DEFAULT %d", name, value)
	}
	between :: proc(low, high: int) -> string {
		return fmt.tprintf("BETWEEN %d AND %d", low, high)
	}
	fragments := [?]string {
		column("video_max_streams_per_room", defaults.maxStreamsPerRoom),
		column("video_max_streams_per_server", defaults.maxStreamsPerServer),
		column("video_max_total_kbps", defaults.maxTotalKbps),
		column("video_camera_max_kbps", defaults.camera.maxKbps),
		column("video_camera_max_fps", defaults.camera.maxFps),
		column("video_screen_max_kbps", defaults.screen.maxKbps),
		column("video_screen_max_width", defaults.screen.maxWidth),
		between(0, common.VIDEO_SETTINGS_STREAMS_MAX),
		between(0, common.VIDEO_SETTINGS_TOTAL_KBPS_MAX),
		between(common.VIDEO_SETTINGS_STREAM_KBPS_MIN, common.VIDEO_SETTINGS_STREAM_KBPS_MAX),
		between(common.VIDEO_SETTINGS_WIDTH_MIN, common.VIDEO_SETTINGS_WIDTH_MAX),
		between(common.VIDEO_SETTINGS_HEIGHT_MIN, common.VIDEO_SETTINGS_HEIGHT_MAX),
		between(common.VIDEO_SETTINGS_FPS_MIN, common.VIDEO_SETTINGS_FPS_MAX),
	}
	for fragment in fragments {
		assert(
			strings.contains(migration.sql, fragment),
			fmt.tprintf("expected migration 20 to hold %q", fragment),
		)
	}
}

// Migration 39 from version 38 with rows: an admin's video settings stay as they are, sound may be
// shared at its default, and nothing else changes.
@(test)
testScreenSoundMigrationUpgradesVersion38AgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	VERSION :: 39
	conn, _ := databaseMigrationTestOpen(t, "screen_sound_v38")
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:VERSION - 1])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 38",
		"INSERT INTO users (nickname, public_key) VALUES ('before', sha256('before')); " +
		"UPDATE server_settings SET registration_mode = 3, video_camera_enabled = false, " +
		"video_screen_enabled = false, video_max_streams_per_room = 3, " +
		"video_screen_max_kbps = 7000",
	)
	SETTINGS_SQL ::
		"SELECT (to_jsonb(s) - 'video_screen_sound_enabled' - 'video_screen_sound_max_kbps')::text " +
		"FROM server_settings s"
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	settings := databaseMigrationTestValue(conn, SETTINGS_SQL)
	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:VERSION])
	testing.expect_value(
		t,
		outcome,
		DatabaseMigrationOutcome{previousVersion = VERSION - 1, version = VERSION},
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:VERSION])
	testing.expect_value(
		t,
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL),
		kept,
	)
	testing.expect_value(t, databaseMigrationTestValue(conn, SETTINGS_SQL), settings)

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	expected := common.VIDEO_SETTINGS_DEFAULT
	expected.cameraEnabled, expected.screenEnabled = false, false
	expected.maxStreamsPerRoom = 3
	expected.screen.maxKbps = 7000
	loaded := databaseVideoTestRun(conn, {})
	testing.expect(t, loaded.found, "expected the row found")
	testing.expect_value(t, loaded.settings, expected)
}

// The migration's defaults and bounds are the ones common/video_protocol.odin holds.
@(test)
testScreenSoundMigrationKeepsItsShape :: proc(t: ^testing.T) {
	migration := DATABASE_MIGRATIONS[38]
	testing.expect_value(t, migration.version, 39)
	defaults := common.VIDEO_SETTINGS_DEFAULT
	fragments := [?]string {
		fmt.tprintf("sound_enabled BOOLEAN NOT NULL DEFAULT %v", defaults.screenSoundEnabled),
		fmt.tprintf("sound_max_kbps INTEGER NOT NULL DEFAULT %d", defaults.screenSoundMaxKbps),
		fmt.tprintf(
			"BETWEEN %d AND %d",
			common.VIDEO_SETTINGS_SOUND_KBPS_MIN,
			common.VIDEO_SETTINGS_SOUND_KBPS_MAX,
		),
	}
	for fragment in fragments {
		testing.expectf(
			t,
			strings.contains(migration.sql, fragment),
			"expected migration 39 to hold %q",
			fragment,
		)
	}
}
