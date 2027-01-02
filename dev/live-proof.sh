#!/usr/bin/env bash
set -euo pipefail

# Live end-to-end proof: builds the server, starts it against the PostgreSQL database named by
# HAYCHAT_DATABASE_*, waits until it reports readiness, checks that the server created
# #general (room 1) on its own, loads the server/sql/auth_bootstrap.sql fixture (for its admin
# account), runs the live client tests against it on 127.0.0.1:12345, and stops the server.
#
# It runs inside the dev image (`./dev.sh live` and `./dev.sh ci`; Forgejo CI runs the former),
# which provides odin on PATH and a reachable database. The server's logs,
# storage, and identity key live in a throwaway directory, so every run starts from scratch.
#
# Usage: dev/live-proof.sh [--all | --harness | --admin | --access | --e2ee | --key-backup |
#                          --message-cache | --message-sync | --registration | --sign-in |
#                          --attachments | --pictures | --edits | --reports | --devices |
#                          --new-account | --database | --voice | --video | --sound | --ui | --sql |
#                          --measure | --e2ee-measure | test_name...]
#   Several of them run one after the other, in the order of --all and not as given.
#   --measure and --e2ee-measure are meant to run alone: with others, the server is built and
#   started for the measurement, and the proofs fill its database before it begins.
#   (no arguments)  the startup auth proof
#   --all           also the two-client room chat, direct message and voice proofs, the headless
#                   harness smoke test, the admin proof, the room access proof, the encryption
#                   key proof, the key backup proof, the message cache and message sync
#                   proofs, the registration proof, the sign-in proof, the attachment and picture
#                   proofs, the message edit proof, the message report proof, the device proof,
#                   the new account proof, the database connection proof, the two-process voice
#                   proof, the video proof, the proof of a shared screen's sound, the GUI automation
#                   smoke test, the server SQL proofs, and the startup failure exit check (what CI
#                   and `./dev.sh ci` run)
#   --harness       only the headless harness smoke test (dev/harness-smoke.sh)
#   --admin         only the admin proof between two headless clients (dev/admin-proof.sh):
#                   a role change pushed live, a locked rename that survives a reconnect, a
#                   kick, a ban that refuses the next sign-in and its unban, and a room made
#                   text-only that ends its voice and refuses joins
#   --access        only the room access proof between three headless clients
#                   (dev/room-access-proof.sh): Admin invite, Member invite with From join and
#                   Full history, leaving, removing, and a room the admin creates without
#                   joining it and still manages
#   --e2ee          only the encryption key proof between headless clients
#                   (dev/e2ee-proof.sh): bundles published and pinned on first use, matching
#                   safety numbers, a verified pin that survives a restart, a key swapped
#                   in the database that shows as a key change until it is trusted, the
#                   encrypted room steps, and (protocol 32) a ban that removes the account from
#                   its encrypted rooms, which it does not read again after an unban, and
#                   (protocol 43) a sign-in that compares key digests and fetches only what
#                   changed, and accounts that have to update, and (protocol 49) messages, an edit
#                   and a room key sealed to a contact's old key, refused and sealed again
#   --key-backup    only the key backup proof (dev/key-backup-proof.sh, #84): an export, an
#                   empty profile that restores it and signs in as the same account with the
#                   same pins, verified flags and room log and opens its old encrypted
#                   messages, a contact who sees no key change, first messages while the
#                   contacts' ML-KEM keys are known only by digest (protocol 43), and a backup
#                   older than the account's encryption key
#   --message-cache only the message cache proof (dev/message-cache-proof.sh, #85): history that
#                   still shows after a restart although the server lost its sealed bytes, with
#                   the edits and deletes made meanwhile, a cache file replaced by an older
#                   copy, one with two damaged records, and one that was removed
#   --message-sync  only the message sync proof (dev/message-sync-proof.sh, protocol 53, #85): a
#                   client that was away fetches messages, edits and deletes by itself, also of
#                   more than 100 direct conversations, waits for a chain's key that the server
#                   lost, notices a cache file that lost its end, a restored backup and a history
#                   with a new name, and tells the server how far it is
#   --registration  only the registration proof (dev/registration-proof.sh): Invite only,
#                   invite codes (an inviter's, expired, revoked and used up), an invite link,
#                   Invite + approval (approved live and declined), a room code that makes a
#                   restricted account and is revoked with its room, the admin key on a fresh
#                   database, and a client the handshake limit refused getting in by itself
#   --sign-in       only the sign-in proof (dev/sign-in-proof.sh, protocols 46 and 56): headless
#                   clients sign in through dev/tools/udp-tap, which records every datagram, and
#                   neither the name nor a key of who signs in, nor the answer, nor a ban and its
#                   reason, nor "you need a code" is readable in the recording
#   --attachments   only the attachment proof (dev/attachment-proof.sh): a 25 MiB upload and
#                   download between client processes while both measure their chat echo
#                   latency against a baseline, a resume after a reconnect, a cancel, files on
#                   a room message, an encrypted direct message and an encrypted room, an
#                   admin removal mid-download and the deploy/sql helpers, and the hourly
#                   sweep and tombstone passes run on request (the main server is then built
#                   with -define:HAYCHAT_TEST_SWEEP=true, also under --all); then, on a second
#                   server with small limits, size and quota refusals, a non-member, a From
#                   join newcomer, AttachFiles taken away, an uploader killed mid-file, and a
#                   deleted room's files gone after the startup sweep
#   --pictures      only the picture proof (dev/picture-proof.sh, #142): which pictures load into
#                   memory by themselves in a direct conversation, a Public room and an encrypted
#                   room, four of them next to three saves while the chat's echo is measured,
#                   pictures that go with their file, message, room and account, and what is
#                   decoded: the pixels of every format, false sizes, and a file that ends the
#                   decoder three times
#   --edits         only the message edit proof (dev/message-edit-proof.sh, protocol 30): room
#                   and direct message edits and deletes between three headless clients, the
#                   edit history, refusals of someone else's message and of a forged edit, an
#                   admin's delete shown as removed by the server, a From join newcomer hearing
#                   nothing of older messages, and a deleted message's file refused
#   --reports       only the message report proof (dev/message-report-proof.sh, protocol 48,
#                   #267): an admin outside an encrypted room reads a message reported there as
#                   verified, also after it was deleted, with its file until then; a direct
#                   message before and after an edit, a moderator's part of the reports, and
#                   forged reports that read "not verified"
#   --devices       only the device proof (dev/device-proof.sh, #86): accounts with several devices,
#                   on a server of its own: direct and #general messages, edits and deletes from
#                   any device to all of them, a device added later, one whose key the sender does
#                   not know, one that was removed, a database restored from before the removal,
#                   new devices that come from a copied profile or a key backup, what an account's
#                   devices tell each other, and the passphrase that locks the account's key on all
#                   of them
#   --new-account   only the new account proof (dev/new-account-proof.sh, #468), on a server of its
#                   own: a computer whose new account is somebody new on the same server, off the
#                   old account's list, with the old one back from its key backup on another
#                   computer, and a server with invites that asks the new one for a code
#   --database      only the database connection proof (dev/database-proof.sh, #74, #276, #291),
#                   with servers and a second PostgreSQL cluster of its own: a second server on the
#                   same database is refused, or waits for one that stops; the server's sessions
#                   ended with pg_terminate_backend, then PostgreSQL stopped for a few seconds,
#                   with requests refused by name and working again without a server restart; the
#                   same with a PostgreSQL that is frozen past the statement limit; and a server
#                   whose lock another session took over gives up, and one whose own hangs waits
#   --voice         only the voice proof between two headless client processes
#                   (dev/voice-proof.sh): a tone through the server into a file sink, checked
#                   with dev/tools/voice-check, then the same through SDL's disk audio driver,
#                   through injected loss, and one voice session per user (two profiles with
#                   one identity key and different device IDs: the second join takes over),
#                   then encrypted voice in an encrypted room (three clients, a removal and
#                   timed key rotations)
#   --video         only the video proof (dev/video-proof.sh, protocol 36, #207): a pattern
#                   camera and screen between headless clients (Low without asking, Watch,
#                   injected loss and recovery, the admin's limits, ShareScreen taken away,
#                   leaving voice), then an encrypted room's sealed video with a forged header
#                   and a removed member
#   --sound         only the proof of a shared screen's sound (dev/sound-proof.sh, protocol 61,
#                   #226): two tones between three headless clients, in a plain and an encrypted
#                   room: heard left and right without a gap, nothing for who does not watch,
#                   deafen, mute, Stop watching and leaving, what ends the sound, loss on both
#                   ways, silence, nothing readable on the network, and the listener's echo
#                   canceller
#   --measure       only the video measurements (dev/video-measure.sh, #212; manual, never in
#                   --all or CI): CPU, latency, loss, bitrate and relay numbers from synthetic
#                   sources between headless clients, with the server built -o:speed
#   --e2ee-measure  only the encryption measurements (dev/e2ee-measure.sh, #244; manual, never in
#                   --all or CI): reconnects, encrypted direct messages and their history, an
#                   encrypted Full history room's Add, encrypted voice joins and key rotations,
#                   and the envelope tables' sizes, with the server built -o:speed; then the bytes
#                   of a sign-in with 100 and 1000 pinned contacts (dev/e2ee-signin-measure.sh,
#                   #259), alone with HAYCHAT_E2EE_MEASURE_ONLY=sign-in, a start with 100 000
#                   cached messages (dev/message-cache-measure.sh, #85), alone with
#                   HAYCHAT_E2EE_MEASURE_ONLY=message-cache, and the first sync of 12 000 messages
#                   (dev/message-sync-measure.sh, #85), alone with =message-sync
#   --ui            only the GUI automation smoke tests (dev/ui-smoke.sh, and for pictures (#142)
#                   dev/ui-pictures-smoke.sh): the real window on SDL's offscreen video driver,
#                   driven by --ui-script; screenshots go to HAYCHAT_UI_SCREENSHOT_DIR when it is
#                   set
#   --sql           only the server proofs: database-backed server tests that run the
#                   user identity, direct message, and default room statements against this
#                   database, the same tests with the first failing on purpose (only it may
#                   fail, and the run must exit), and the check that a failed startup exits
#                   with status 1
#   test_name...    the given client test procedures, e.g. client.testFoo
#
# Every step runs under `timeout` (run_step below), so a hung client, proof or test binary fails
# the run within minutes instead of using up CI's job limit. The limits are generous (several
# times a normal run, compile included): client tests 20 minutes, the harness, admin, access,
# key backup, message cache, edit, report, device, picture (in the window too), registration,
# sign-in and database proofs 10, the voice, video, sound, GUI and attachment proofs 15, the encryption
# proof 20, the SQL proof 20, its failing run 2, the failed startup check 1, and the video and
# encryption measurements 30.
# HAYCHAT_LIVE_STEP_TIMEOUT_SECS replaces every limit (for a slow machine, or a short one while
# debugging). A step that times out prints "[live] STEP timed out after N s" and the run fails;
# timeout signals the step's whole process group, then kills it 30 seconds later if it is still
# there.

repo_dir=$(cd -- "$(dirname -- "$0")/.." >/dev/null 2>&1 && pwd)
ready_timeout_secs=${HAYCHAT_SERVER_READY_TIMEOUT_SECS:-60}

STARTUP_AUTH_TEST=client.testClientServerTransportCanEstablishLiveStartupAuthOverENet
ROOM_CHAT_TEST=client.testClientServerTransportCanSendLiveRoomChatBetweenTwoAuthenticatedClients
DIRECT_MESSAGE_TEST=client.testClientServerTransportCanExchangeLiveDirectMessagesBetweenTwoClients
VOICE_TEST=client.testClientVoiceLiveToneReachesSecondClientThroughServer
# The first SQL test fails on purpose in a second run (see the SQL proof below).
SQL_FAILURE_TEST=server.testAbandonedSQLTestReleasesItsConnectionAgainstPostgreSQL
SQL_TESTS=$SQL_FAILURE_TEST
SQL_TESTS+=,server.testDirectMessageStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testDefaultRoomStatementAgainstPostgreSQL
SQL_TESTS+=,server.testUserIdentityStatementAgainstPostgreSQL
SQL_TESTS+=,server.testLookAlikeNamesAgainstPostgreSQL
SQL_TESTS+=,server.testRenameWhenAskedWithHiddenCharactersAgainstPostgreSQL
SQL_TESTS+=,server.testUnknownKeysReadNoUsersAgainstPostgreSQL
SQL_TESTS+=,server.testNameCaseIgnoresTheLocaleAgainstPostgreSQL
SQL_TESTS+=,server.testNameKeyIsOfTheCleanedNameAgainstPostgreSQL
SQL_TESTS+=,server.testClaimBesideALookAlikeAgainstPostgreSQL
SQL_TESTS+=,server.testUserIdentityErrorsThatPassAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsCreateFreshSchemaAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsAdoptRC1SchemaAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsAdoptProtocol7RoomsAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsRefuseNewerSchemaAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsRefuseUnrecognisedSchemaAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsRollBackFailedMigrationAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsApplyNewMigrationOnceAgainstPostgreSQL
SQL_TESTS+=,server.testMigrationsRefuseInconsistentVersionsAgainstPostgreSQL
SQL_TESTS+=,server.testReadMarkersMigrationOnFreshSchemaAgainstPostgreSQL
SQL_TESTS+=,server.testReadMarkersMigrationBackfillsRC1AgainstPostgreSQL
SQL_TESTS+=,server.testReadMarkersMigrationUpgradesVersion1AgainstPostgreSQL
SQL_TESTS+=,server.testRoomUnreadRulesAgainstPostgreSQL
SQL_TESTS+=,server.testMarkRoomReadMovesForwardClampsAndChecksMembershipAgainstPostgreSQL
SQL_TESTS+=,server.testDirectUnreadAndMarkReadAgainstPostgreSQL
SQL_TESTS+=,server.testAdminIdentityLockAndBanAgainstPostgreSQL
SQL_TESTS+=,server.testAdminActionStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomTypeStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testAdminMigrationUpgradesVersion2AgainstPostgreSQL
SQL_TESTS+=,server.testRoomAccessModeRulesAgainstPostgreSQL
SQL_TESTS+=,server.testRoomAccessFromJoinHistoryAgainstPostgreSQL
SQL_TESTS+=,server.testRoomAccessMigrationUpgradesVersion3AgainstPostgreSQL
SQL_TESTS+=,server.testUserEncryptionKeyStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testUserEncryptionKeysMigrationUpgradesVersion4AgainstPostgreSQL
SQL_TESTS+=,server.testEncryptedDirectMessageStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testEncryptedDirectMessagesMigrationUpgradesVersion5AgainstPostgreSQL
SQL_TESTS+=,server.testRoomLogAppendRulesAgainstPostgreSQL
SQL_TESTS+=,server.testRoomLogFullRoomAgainstPostgreSQL
SQL_TESTS+=,server.testRestrictedMemberGetsRoomLogKeysAgainstPostgreSQL
SQL_TESTS+=,server.testBanRemovesFromEncryptedRoomsAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseBanRemovesFromEncryptedRoomsAgainstPostgreSQL
SQL_TESTS+=,server.testBanReportsLockedEncryptedRoomAgainstPostgreSQL
SQL_TESTS+=,server.testBanRemovesLogManagersAgainstPostgreSQL
SQL_TESTS+=,server.testRoomLogRepairAgainstPostgreSQL
SQL_TESTS+=,server.testRoomLogTruncateHelperAgainstPostgreSQL
SQL_TESTS+=,server.testRoomLogMigrationUpgradesVersion6AgainstPostgreSQL
SQL_TESTS+=,server.testRoomSenderChainStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomSenderChainsMigrationUpgradesVersion7AgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeyForwardStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeyRejectAndStaleWrapsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeyForwardsMigrationUpgradesVersion8AgainstPostgreSQL
SQL_TESTS+=,server.testSignedMessagesMigrationUpgradesVersion9AgainstPostgreSQL
SQL_TESTS+=,server.testRolesMigrationUpgradesVersion10AgainstPostgreSQL
SQL_TESTS+=,server.testRoleStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRolePermissionsInOtherStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomPermissionsMigrationUpgradesVersion11AgainstPostgreSQL
SQL_TESTS+=,server.testRoomPermissionChecksAgainstPostgreSQL
SQL_TESTS+=,server.testEncryptedRoomPermissionsAgainstPostgreSQL
SQL_TESTS+=,server.testRoleRoomMembershipAgainstPostgreSQL
SQL_TESTS+=,server.testRegistrationMigrationUpgradesVersion12AgainstPostgreSQL
SQL_TESTS+=,server.testRegisterStatementAgainstPostgreSQL
SQL_TESTS+=,server.testIdentityRegistrationPathsAgainstPostgreSQL
SQL_TESTS+=,server.testInviteStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRegistrationRequestStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testRestrictedAccountsAgainstPostgreSQL
SQL_TESTS+=,server.testRestrictedVisibilityAgainstPostgreSQL
SQL_TESTS+=,server.testRoomCodeRequestWhoseRoomChangedAgainstPostgreSQL
SQL_TESTS+=,server.testRoomChangeRevokesItsCodesAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentsMigrationUpgradesVersion13AgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentBeginStatementAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentUploadStepsAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentSweeperAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentsOnMessagesMigrationUpgradesVersion14AgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentBindingInRoomMessagesAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentBindingInDirectMessagesAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentDownloadCheckAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRoomDeletionSweepsItsFilesAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRemovalAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentUsageAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentSQLRemovalFileIsDeletedByTheHourlyPassAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentTombstoneFilesAreDoneOnceAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentSumsUseTheirIndexesAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRemovalLogIsPrunedAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentScaleMigrationUpgradesAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRemovalsMigrationUpgradesVersion15AgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRemovalLogAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentRemovalLogListingAgainstPostgreSQL
SQL_TESTS+=,server.testAttachmentMissingFileMarkAgainstPostgreSQL
SQL_TESTS+=,server.testMessageEditsMigrationUpgradesVersion16AgainstPostgreSQL
SQL_TESTS+=,server.testRoomMessageEditsAndDeletesAgainstPostgreSQL
SQL_TESTS+=,server.testMessageDeleteRemovesItsFilesAgainstPostgreSQL
SQL_TESTS+=,server.testDirectMessageEditsAndDeletesAgainstPostgreSQL
SQL_TESTS+=,server.testRemovedEditsStayReservedAgainstPostgreSQL
SQL_TESTS+=,server.testRoomMessageOutcomesAgainstPostgreSQL
SQL_TESTS+=,server.testRoomOutcomesAreForWhoAskedAgainstPostgreSQL
SQL_TESTS+=,server.testOutcomesKeepTheirChangeNumbersAgainstPostgreSQL
SQL_TESTS+=,server.testDirectMessageOutcomesAgainstPostgreSQL
SQL_TESTS+=,server.testAdminOutcomesAgainstPostgreSQL
SQL_TESTS+=,server.testDeleteV1HistoryHelperAgainstPostgreSQL
SQL_TESTS+=,server.testChangeNotificationsMigrationUpgradesVersion17AgainstPostgreSQL
SQL_TESTS+=,server.testRestrictedChangeInTheDatabaseReachesSessionsAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseChangesMigrationUpgradesVersion22AgainstPostgreSQL
SQL_TESTS+=,server.testAccountChangeStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testAccountChangesInTheDatabaseReachSessionsAgainstPostgreSQL
SQL_TESTS+=,server.testVideoRoomPermissionsMigrationUpgradesVersion18AgainstPostgreSQL
SQL_TESTS+=,server.testVideoSettingsMigrationUpgradesVersion19AgainstPostgreSQL
SQL_TESTS+=,server.testVideoSettingsStatementsAgainstPostgreSQL
SQL_TESTS+=,server.testEncryptionKeyBundleV2MigrationUpgradesVersion20AgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeyEnvelopeWrapsAgainstPostgreSQL
SQL_TESTS+=,server.testEnvelopeV2MigrationUpgradesVersion21AgainstPostgreSQL
SQL_TESTS+=,server.testRemovalKindsMigrationUpgradesVersion23AgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportsMigrationUpgradesVersion25AgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportFilingRulesAgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportEvidenceAgainstPostgreSQL
SQL_TESTS+=,server.testReportEnvelopeCoreSQLAgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportHandlersAgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportFilesAgainstPostgreSQL
SQL_TESTS+=,server.testMessageReportRetentionAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseServerLockIsHeldByOneSessionAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerOpensItsConnectionAgainAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerNeverRunsALostStatementAgainAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerGivesUpOnAChangedSchemaAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerGivesUpOnAnotherDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseExecAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerWaitsForItsOwnSessionAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseReopenerKnowsItsOwnSessionsAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerReportsItsMigrationsAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerStopsASlowMigrationAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerIsNotSurprisedByAStatementItGaveUpAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerGivesATransactionUpAsAWholeAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerGivesDeviceListsUpAsAWholeAgainstPostgreSQL
SQL_TESTS+=,server.testDatabaseWorkerLetsALongRequestFinishAgainstPostgreSQL
SQL_TESTS+=,server.testMessageModerationAgainstPostgreSQL
SQL_TESTS+=,server.testManageMessagesGrantsAgainstPostgreSQL
SQL_TESTS+=,server.testRoleHierarchyMigrationUpgradesVersion24AgainstPostgreSQL
SQL_TESTS+=,server.testDevicesMigrationUpgradesVersion27AgainstPostgreSQL
SQL_TESTS+=,server.testDeviceSignInAgainstPostgreSQL
SQL_TESTS+=,server.testDeviceListStoreAgainstPostgreSQL
SQL_TESTS+=,server.testDeviceLimitsAgainstPostgreSQL
SQL_TESTS+=,server.testDeviceBundlesAgainstPostgreSQL
SQL_TESTS+=,server.testRoleHierarchyOnAccountsAgainstPostgreSQL
SQL_TESTS+=,server.testRoleHierarchyOnRolesAgainstPostgreSQL
SQL_TESTS+=,server.testRoleHierarchyNeverEscalatesAgainstPostgreSQL
SQL_TESTS+=,server.testModerationLogAgainstPostgreSQL
SQL_TESTS+=,server.testOperatorHelpersWriteTheModerationLogAgainstPostgreSQL
SQL_TESTS+=,server.testBansListAgainstPostgreSQL
SQL_TESTS+=,server.testBannedActorsAgainstPostgreSQL
SQL_TESTS+=,server.testBannedTargetsKeepTheirRolesAgainstPostgreSQL
SQL_TESTS+=,server.testAdminKeyClaimIsLoggedAgainstPostgreSQL
SQL_TESTS+=,server.testModeratorBanRemovesFromEncryptedRoomsAgainstPostgreSQL
SQL_TESTS+=,server.testRefusedStatementsDoNotShowTheRowAgainstPostgreSQL
SQL_TESTS+=,server.testRefusedCommitIsLoggedAgainstPostgreSQL
SQL_TESTS+=,server.testLostConnectionIsNoFailedStatementAgainstPostgreSQL
SQL_TESTS+=,server.testEncryptionKeyNamesAreTheClientsOnesAgainstPostgreSQL
SQL_TESTS+=,server.testOutdatedWrapsAreRefusedByNameAgainstPostgreSQL
SQL_TESTS+=,server.testStoredDirectMessagesNeedNamedKeysAgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeyEnvelopeOpensForEveryMemberAgainstPostgreSQL
SQL_TESTS+=,server.testNamedKeysMigrationUpgradesVersion26AgainstPostgreSQL
SQL_TESTS+=,server.testBansBeyondOnePageAgainstPostgreSQL
SQL_TESTS+=,server.testModerationLogOfOnePersonAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAdminAndRestrictedAccountsAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountOnceAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountInviteCodesAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountRefusalsAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountErrorsChangeNothingAgainstPostgreSQL
SQL_TESTS+=,server.testReplaceAccountEncryptedRoomsAgainstPostgreSQL
SQL_TESTS+=,server.testNewAccountsListAgainstPostgreSQL
SQL_TESTS+=,server.testReplacedAccountsMigrationUpgradesAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testModerationByActorMigrationKeepsTheLogAgainstPostgreSQL
SQL_TESTS+=,server.testMessageReferencesAreIndexedAgainstPostgreSQL
SQL_TESTS+=,server.testInviteRolesAreLoggedAgainstPostgreSQL
SQL_TESTS+=,server.testPictureSizeStaysSignedAgainstPostgreSQL
SQL_TESTS+=,server.testPictureSizeMigrationUpgradesAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testRoomSyncMatchesTheRuleAgainstPostgreSQL
SQL_TESTS+=,server.testDirectSyncMatchesTheRuleAgainstPostgreSQL
SQL_TESTS+=,server.testChangedDirectsAreCompleteAgainstPostgreSQL
SQL_TESTS+=,server.testChangeNumbersCommitInOrderAgainstPostgreSQL
SQL_TESTS+=,server.testSyncMarksAgainstPostgreSQL
SQL_TESTS+=,server.testUnreadableSyncItemFailsItsPageAgainstPostgreSQL
SQL_TESTS+=,server.testHistoryWithoutSealedBytesAgainstPostgreSQL
SQL_TESTS+=,server.testHistoryIDAgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeysSayHowFarTheyGoAgainstPostgreSQL
SQL_TESTS+=,server.testJoinedNumberLiesBelowWhatAMemberSeesAgainstPostgreSQL
SQL_TESTS+=,server.testJoinedNumberLiesBelowTheEditsOfAMessageAgainstPostgreSQL
SQL_TESTS+=,server.testMessagesGetANewNumberForWhatTheyLoseAgainstPostgreSQL
SQL_TESTS+=,server.testSealedBytesAreTheStoredOnesEverywhereAgainstPostgreSQL
SQL_TESTS+=,server.testMessageSyncMigrationNumbersAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testMessageSyncMigrationOnAnEmptyDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testJoinedChangeMigrationPutsRowsRightAgainstPostgreSQL
SQL_TESTS+=,server.testShortNamesMigrationReplacesTheOldCheckAgainstPostgreSQL
SQL_TESTS+=,server.testNamesOfTwoCharactersAgainstPostgreSQL
# Files kept for a message report (#316): who gets them, when they are held and when they go, what
# their sender can see of it, and the migration on a filled schema.
SQL_TESTS+=,server.testHeldFilesAreForTheHandlersAgainstPostgreSQL
SQL_TESTS+=,server.testHeldFilesNeedAnOpenReportAgainstPostgreSQL
SQL_TESTS+=,server.testHeldFilesEndAgainstPostgreSQL
SQL_TESTS+=,server.testHeldFilesOfOnesOwnRemovalAgainstPostgreSQL
SQL_TESTS+=,server.testHeldFilesTellTheSenderNothingAgainstPostgreSQL
SQL_TESTS+=,server.testHeldFilesMigrationUpgradesAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testMessageDevicesMigrationKeepsAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testDirectMessageGoesToEveryDeviceAgainstPostgreSQL
SQL_TESTS+=,server.testDirectMessageWrapsAreComparedAgainstPostgreSQL
SQL_TESTS+=,server.testMessageSignerVerdictsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomMessageSignersAgainstPostgreSQL
SQL_TESTS+=,server.testReportsOfDeletedMessagesNeedTheirDeviceAgainstPostgreSQL
SQL_TESTS+=,server.testSealedRoomSignersAgainstPostgreSQL
SQL_TESTS+=,server.testLostAnswersKeepEveryDevicesWrapAgainstPostgreSQL
SQL_TESTS+=,server.testMemberLogNamesDevicesAgainstPostgreSQL
SQL_TESTS+=,server.testMemberLogDevicesAreRepairedAgainstPostgreSQL
SQL_TESTS+=,server.testMemberLogPagesAgainstPostgreSQL
SQL_TESTS+=,server.testServerHelpsAgainstLostDeviceAgainstPostgreSQL
SQL_TESTS+=,server.testServerHelpsInOldRoomAgainstPostgreSQL
SQL_TESTS+=,server.testRoomKeysPerDeviceAgainstPostgreSQL
SQL_TESTS+=,server.testSealedMessagesOnDeviceChainsAgainstPostgreSQL
SQL_TESTS+=,server.testRoomDevicesMigrationKeepsAFilledDatabaseAgainstPostgreSQL
SQL_TESTS+=,server.testOwnDeviceMessagesWaitForEveryDeviceAgainstPostgreSQL
SQL_TESTS+=,server.testOwnDeviceMessagesAreRefusedAgainstPostgreSQL
SQL_TESTS+=,server.testOwnDeviceMailboxHasRoomForEveryoneAgainstPostgreSQL
SQL_TESTS+=,server.testOwnDeviceMessagesGoWithAgeAndDevicesAgainstPostgreSQL
SQL_TESTS+=,server.testOwnDeviceMessagesMigrationAgainstPostgreSQL
SQL_TESTS+=,server.testScreenSoundMigrationUpgradesVersion38AgainstPostgreSQL
# Skipped here: it only measures, with HAYCHAT_CRYPTO_BENCH=1.
SQL_TESTS+=,server.testRoomDevicesBenchAgainstPostgreSQL

tests=("$STARTUP_AUTH_TEST")
run_harness=false
run_admin=false
run_access=false
run_e2ee=false
run_key_backup=false
run_message_cache=false
run_message_sync=false
run_registration=false
run_sign_in=false
run_attachments=false
run_pictures=false
run_edits=false
run_reports=false
run_devices=false
run_new_account=false
run_database=false
run_voice=false
run_video=false
run_sound=false
run_measure=false
run_e2ee_measure=false
run_ui=false
run_sql=false
run_startup_failure=false
if [[ $# -gt 0 ]]; then
	tests=()
fi
while [[ $# -gt 0 ]]; do
	case "$1" in
		--all)
			tests+=("$STARTUP_AUTH_TEST" "$ROOM_CHAT_TEST" "$DIRECT_MESSAGE_TEST" "$VOICE_TEST")
			run_harness=true
			run_admin=true
			run_access=true
			run_e2ee=true
			run_key_backup=true
			run_message_cache=true
			run_message_sync=true
			run_registration=true
			run_sign_in=true
			run_attachments=true
			run_pictures=true
			run_edits=true
			run_reports=true
			run_devices=true
			run_new_account=true
			run_database=true
			run_voice=true
			run_video=true
			run_sound=true
			run_ui=true
			run_sql=true
			run_startup_failure=true
			;;
		--harness)
			run_harness=true
			;;
		--admin)
			run_admin=true
			;;
		--access)
			run_access=true
			;;
		--e2ee)
			run_e2ee=true
			;;
		--key-backup)
			run_key_backup=true
			;;
		--message-cache)
			run_message_cache=true
			;;
		--message-sync)
			run_message_sync=true
			;;
		--registration)
			run_registration=true
			;;
		--sign-in)
			run_sign_in=true
			;;
		--attachments)
			run_attachments=true
			;;
		--pictures)
			run_pictures=true
			;;
		--edits)
			run_edits=true
			;;
		--reports)
			run_reports=true
			;;
		--devices)
			run_devices=true
			;;
		--new-account)
			run_new_account=true
			;;
		--database)
			run_database=true
			;;
		--voice)
			run_voice=true
			;;
		--video)
			run_video=true
			;;
		--sound)
			run_sound=true
			;;
		--measure)
			run_measure=true
			;;
		--e2ee-measure)
			run_e2ee_measure=true
			;;
		--ui)
			run_ui=true
			;;
		--sql)
			run_sql=true
			run_startup_failure=true
			;;
		-*)
			echo "live-proof.sh: unknown option: $1" >&2
			exit 2
			;;
		*) tests+=("$1") ;;
	esac
	shift
done

runtime_dir=$(mktemp -d -t haychat-live.XXXXXX)
server_bin="$runtime_dir/server"
# The server as released: what the proofs' own second servers and the failed startup run.
plain_server_bin=$server_bin
server_log="$runtime_dir/server.log"
server_pid=""

export HAYCHAT_LOG_DIR="$runtime_dir/logs"
export HAYCHAT_FILE_STORAGE_PATH="$runtime_dir/storage"
export HAYCHAT_SERVER_IDENTITY_FILE="$runtime_dir/storage/server_identity.json"
# Attachments (protocol 26): the blob directory the attachment proof inspects, and a free-disk
# reserve small enough for a CI runner's temporary directory.
export HAYCHAT_ATTACHMENT_DIR="$runtime_dir/attachments"
export HAYCHAT_ATTACHMENT_MIN_FREE_BYTES=$((64 * 1024 * 1024))

stop_server() {
	if [[ -z "$server_pid" ]] || ! kill -0 "$server_pid" 2>/dev/null; then
		return 0
	fi

	# SIGINT lets the server shut its worker processes down cleanly.
	kill -INT "$server_pid" 2>/dev/null || true
	for _ in $(seq 1 50); do
		kill -0 "$server_pid" 2>/dev/null || return 0
		sleep 0.1
	done
	echo "Server did not stop after SIGINT; killing it" >&2
	kill -KILL "$server_pid" 2>/dev/null || true
}

print_server_log() {
	echo "---- server log ($server_log) ----" >&2
	cat "$server_log" >&2 || true
	echo "---- end server log ----" >&2
}

on_exit() {
	local status=$?
	stop_server
	if [[ $status -ne 0 ]]; then
		print_server_log
	elif [[ "${run_measure:-false}" == true ]]; then
		# The shutdown [Status] line's video relay pairs over the whole measurement.
		echo "==> [live] video relay counters at shutdown:"
		grep -F '[Status]' "$server_log" | tail -n 1 | tr ' ' '\n' |
			grep -E '^video_' | sed 's/^/    /' || true
	elif [[ "${run_attachments:-false}" == true ]]; then
		# The shutdown [Status] line's attachment pairs: the router thread's time in file
		# crypto (attachment_crypto_ms) for the bytes it sealed and opened.
		echo "==> [live] attachment counters at shutdown:"
		grep -F '[Status]' "$server_log" | tail -n 1 | tr ' ' '\n' |
			grep -E '^(storage_|attachment_)' | sed 's/^/    /' || true
	fi
	rm -rf -- "$runtime_dir"
	exit "$status"
}
trap on_exit EXIT

wait_for_server_ready() {
	local deadline=$((SECONDS + ready_timeout_secs))
	while ((SECONDS < deadline)); do
		if grep -Fq "=== Server Running ===" "$server_log"; then
			return 0
		fi
		# Checked before the exit test: a failed start prints [Startup] and then exits with
		# status 1, and the log line says more than the exit does.
		if grep -Fq "[Startup]" "$server_log"; then
			echo "Server failed during startup" >&2
			return 1
		fi
		if ! kill -0 "$server_pid" 2>/dev/null; then
			echo "Server exited before reporting readiness" >&2
			return 1
		fi
		sleep 0.1
	done
	echo "Timed out waiting for server readiness after ${ready_timeout_secs}s" >&2
	return 1
}

# run_step LIMIT_SECS LABEL COMMAND...: runs COMMAND under timeout (see the top of this file).
run_step() {
	local limit=$1 label=$2 status=0
	shift 2
	limit=${HAYCHAT_LIVE_STEP_TIMEOUT_SECS:-$limit}
	timeout --kill-after=30 "$limit" "$@" || status=$?
	if [[ $status -eq 124 || $status -eq 137 ]]; then
		echo "[live] $label timed out after ${limit} s" >&2
	fi
	return "$status"
}

cd "$repo_dir"

echo "==> [live] building server"
server_build_flags=()
# The measurements time the relay as released.
[[ "$run_measure" == true || "$run_e2ee_measure" == true ]] && server_build_flags=(-o:speed)
if [[ "$run_attachments" == true ]]; then
	# The attachment proof runs the hourly passes in the running server (#144), which only a
	# build with this define can do; it checks that the plain one cannot.
	plain_server_bin="$runtime_dir/server-plain"
	odin build server -out:"$plain_server_bin"
	server_build_flags+=(-define:HAYCHAT_TEST_SWEEP=true)
fi
odin build server "${server_build_flags[@]}" -out:"$server_bin"

database_target="${HAYCHAT_DATABASE_USER:-haychat}@${HAYCHAT_DATABASE_URL:-localhost}"
database_target+=":${HAYCHAT_DATABASE_PORT:-5432}/${HAYCHAT_DATABASE_NAME:-haychat}"
echo "==> [live] starting server against $database_target"
# The encryption measurements time many reconnects from one address, which must not wait for its
# handshake limit (#258). Everything else runs under the default.
[[ "$run_e2ee_measure" == true ]] && export HAYCHAT_HANDSHAKE_IP_BURST=0
# The video measurements have a stream of 20 Mbit/s (#284), which the defaults hold below 17. No
# other stream there comes near either.
[[ "$run_measure" == true ]] && export HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION=60000 \
	HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND=9000
"$server_bin" >"$server_log" 2>&1 &
server_pid=$!
wait_for_server_ready
echo "==> [live] server is ready"

live_psql() {
	PGPASSWORD="${HAYCHAT_DATABASE_PASS:-haychat}" psql -q -X -v ON_ERROR_STOP=1 \
		-h "${HAYCHAT_DATABASE_URL:-localhost}" -p "${HAYCHAT_DATABASE_PORT:-5432}" \
		-U "${HAYCHAT_DATABASE_USER:-haychat}" -d "${HAYCHAT_DATABASE_NAME:-haychat}" "$@"
}

# The server creates #general on an empty database before it reports readiness, and the chat
# proofs post to it, so check it is there before anything else touches the rooms.
rooms=$(live_psql -tA -c "SELECT string_agg(id || ':' || name, ',') FROM rooms")
if [[ "$rooms" != "1:general" ]]; then
	echo "Expected the server to create #general as room 1, found rooms: ${rooms:-none}" >&2
	exit 1
fi
echo "==> [live] server created #general"

# The room no longer depends on the fixture; it adds the admin and haypeer accounts. It loads
# before any live client connects, and the fixture's room upsert keeps #general as room 1.
echo "==> [live] loading server/sql/auth_bootstrap.sql"
live_psql -f server/sql/auth_bootstrap.sql >/dev/null

if [[ ${#tests[@]} -gt 0 ]]; then
	test_names=$(IFS=,; echo "${tests[*]}")
	echo "==> [live] running ${test_names}"
	# The voice proof needs libopus; as in check.sh, a missing one fails instead of skipping.
	run_step 1200 "client tests" env HAYCHAT_LIVE_STARTUP_AUTH=1 \
		HAYCHAT_REQUIRE_OPUS="${HAYCHAT_REQUIRE_OPUS:-1}" odin test client \
		-define:ODIN_TEST_FANCY=false \
		-define:ODIN_TEST_NAMES="$test_names"
fi

if [[ "$run_harness" == true ]]; then
	echo "==> [live] running dev/harness-smoke.sh"
	run_step 600 "dev/harness-smoke.sh" dev/harness-smoke.sh 127.0.0.1:12345
fi

if [[ "$run_admin" == true ]]; then
	echo "==> [live] running dev/admin-proof.sh"
	run_step 600 "dev/admin-proof.sh" env HAYCHAT_REQUIRE_OPUS="${HAYCHAT_REQUIRE_OPUS:-1}" \
		dev/admin-proof.sh 127.0.0.1:12345
fi

if [[ "$run_voice" == true ]]; then
	echo "==> [live] running dev/voice-proof.sh"
	run_step 900 "dev/voice-proof.sh" dev/voice-proof.sh 127.0.0.1:12345
fi

if [[ "$run_ui" == true ]]; then
	echo "==> [live] running dev/ui-smoke.sh"
	run_step 900 "dev/ui-smoke.sh" dev/ui-smoke.sh 127.0.0.1:12345
	echo "==> [live] running dev/ui-pictures-smoke.sh"
	run_step 600 "dev/ui-pictures-smoke.sh" dev/ui-pictures-smoke.sh 127.0.0.1:12345
fi

# After the GUI proof, so the Admin section it scrolls through lists only the rooms the earlier
# proofs made.
if [[ "$run_access" == true ]]; then
	echo "==> [live] running dev/room-access-proof.sh"
	run_step 600 "dev/room-access-proof.sh" dev/room-access-proof.sh 127.0.0.1:12345
fi

# After the GUI proof too: its key swap leaves one account without an identity key.
if [[ "$run_e2ee" == true ]]; then
	echo "==> [live] running dev/e2ee-proof.sh"
	run_step 1200 "dev/e2ee-proof.sh" dev/e2ee-proof.sh 127.0.0.1:12345
fi

# After the GUI proof, so its accounts and room stay out of the lists that one scrolls through.
if [[ "$run_key_backup" == true ]]; then
	echo "==> [live] running dev/key-backup-proof.sh"
	run_step 600 "dev/key-backup-proof.sh" dev/key-backup-proof.sh 127.0.0.1:12345
fi

# It overwrites stored messages of its own room and conversation, which no other proof reads.
if [[ "$run_message_cache" == true ]]; then
	echo "==> [live] running dev/message-cache-proof.sh"
	run_step 600 "dev/message-cache-proof.sh" dev/message-cache-proof.sh 127.0.0.1:12345
fi

# It adds 120 accounts, overwrites stored messages like the one before, and gives the history a new
# name, after which every client of the others would only read its encrypted messages once more.
if [[ "$run_message_sync" == true ]]; then
	echo "==> [live] running dev/message-sync-proof.sh"
	run_step 600 "dev/message-sync-proof.sh" dev/message-sync-proof.sh 127.0.0.1:12345
fi

# After the GUI and encryption proofs: it switches the server's registration mode (and back, also
# when it fails), and its restricted account and requests would change what they list. It runs
# a second server, on a fresh database it creates and drops, from the plain server binary.
if [[ "$run_registration" == true ]]; then
	echo "==> [live] running dev/registration-proof.sh"
	run_step 600 "dev/registration-proof.sh" env HAYCHAT_SERVER_BIN="$plain_server_bin" \
		dev/registration-proof.sh 127.0.0.1:12345
fi

# Like the registration proof it switches the registration mode and restores it.
if [[ "$run_sign_in" == true ]]; then
	echo "==> [live] running dev/sign-in-proof.sh"
	run_step 600 "dev/sign-in-proof.sh" dev/sign-in-proof.sh 127.0.0.1:12345
fi

# After those two, which restore the Open mode the attachment clients sign up in. Like the
# registration proof, the attachment proof runs a second server from that binary, on a fresh
# database it creates and drops (port 12347), with small limits it may restart.
if [[ "$run_attachments" == true ]]; then
	echo "==> [live] running dev/attachment-proof.sh"
	run_step 900 "dev/attachment-proof.sh" env HAYCHAT_SERVER_BIN="$plain_server_bin" \
		HAYCHAT_ATTACHMENT_PROOF_SERVER_PID="$server_pid" \
		dev/attachment-proof.sh 127.0.0.1:12345
fi

# It switches the registration mode too, and restores it.
if [[ "$run_pictures" == true ]]; then
	echo "==> [live] running dev/picture-proof.sh"
	run_step 600 "dev/picture-proof.sh" dev/picture-proof.sh 127.0.0.1:12345
fi

# After the attachment proof: its admin deletes messages and files in #general, which no later
# proof reads.
if [[ "$run_edits" == true ]]; then
	echo "==> [live] running dev/message-edit-proof.sh"
	run_step 600 "dev/message-edit-proof.sh" dev/message-edit-proof.sh 127.0.0.1:12345
fi

if [[ "$run_reports" == true ]]; then
	echo "==> [live] running dev/message-report-proof.sh"
	run_step 600 "dev/message-report-proof.sh" env HAYCHAT_SERVER_LOG="$server_log" \
		dev/message-report-proof.sh 127.0.0.1:12345
fi

# On a server and a fresh database of its own (UDP port 12354).
if [[ "$run_devices" == true ]]; then
	echo "==> [live] running dev/device-proof.sh"
	run_step 600 "dev/device-proof.sh" env HAYCHAT_SERVER_BIN="$plain_server_bin" \
		dev/device-proof.sh
fi

# The same on UDP port 12355.
if [[ "$run_new_account" == true ]]; then
	echo "==> [live] running dev/new-account-proof.sh"
	run_step 300 "dev/new-account-proof.sh" env HAYCHAT_SERVER_BIN="$plain_server_bin" \
		dev/new-account-proof.sh
fi

# It leaves the running server and its database alone: its own servers (UDP ports 12348 to 12353)
# run on a PostgreSQL cluster it may stop, and on databases it creates and drops.
if [[ "$run_database" == true ]]; then
	echo "==> [live] running dev/database-proof.sh"
	run_step 600 "dev/database-proof.sh" env HAYCHAT_SERVER_BIN="$plain_server_bin" \
		dev/database-proof.sh
fi

# After the GUI proof (its rooms stay out of the Admin section it scrolls through). It changes
# the server's video settings and restores them, also when it fails.
if [[ "$run_video" == true ]]; then
	echo "==> [live] running dev/video-proof.sh"
	run_step 900 "dev/video-proof.sh" dev/video-proof.sh 127.0.0.1:12345
fi

# It also switches the sound of shared screens off for a moment.
if [[ "$run_sound" == true ]]; then
	echo "==> [live] running dev/sound-proof.sh"
	run_step 900 "dev/sound-proof.sh" dev/sound-proof.sh 127.0.0.1:12345
fi

if [[ "$run_measure" == true ]]; then
	echo "==> [live] running dev/video-measure.sh"
	run_step 1800 "dev/video-measure.sh" env HAYCHAT_MEASURE_SERVER_PID="$server_pid" \
		dev/video-measure.sh 127.0.0.1:12345
fi

if [[ "$run_e2ee_measure" == true ]]; then
	measure_only=${HAYCHAT_E2EE_MEASURE_ONLY:-}
	if [[ -z "$measure_only" ]]; then
		echo "==> [live] running dev/e2ee-measure.sh"
		run_step 1800 "dev/e2ee-measure.sh" env HAYCHAT_MEASURE_SERVER_PID="$server_pid" \
			dev/e2ee-measure.sh 127.0.0.1:12345
	fi
	if [[ -z "$measure_only" || "$measure_only" == message-cache ]]; then
		echo "==> [live] running dev/message-cache-measure.sh"
		run_step 600 "dev/message-cache-measure.sh" dev/message-cache-measure.sh 127.0.0.1:12345
	fi
	if [[ -z "$measure_only" || "$measure_only" == message-sync ]]; then
		echo "==> [live] running dev/message-sync-measure.sh"
		run_step 900 "dev/message-sync-measure.sh" dev/message-sync-measure.sh 127.0.0.1:12345
	fi
	# Only when it is asked for: it needs a server that takes device lists.
	if [[ "$measure_only" == key-forwards ]]; then
		echo "==> [live] running dev/key-forwards-measure.sh"
		run_step 1800 "dev/key-forwards-measure.sh" env HAYCHAT_MEASURE_SERVER_PID="$server_pid" \
			dev/key-forwards-measure.sh 127.0.0.1:12345
	fi
	# Last: its contacts stay in the user list, which every later sign-in downloads.
	if [[ -z "$measure_only" || "$measure_only" == sign-in ]]; then
		echo "==> [live] running dev/e2ee-signin-measure.sh"
		run_step 600 "dev/e2ee-signin-measure.sh" dev/e2ee-signin-measure.sh 127.0.0.1:12345
	fi
fi

# Runs last so its accounts (which it deletes again) never meet the client proofs. It shares
# the running server's database, which is safe: its migration run finds the database the server
# just migrated and changes nothing, it touches only accounts it created itself, and the
# migration tests work in schemas of their own that they drop again.
if [[ "$run_sql" == true ]]; then
	echo "==> [live] running server SQL proof ${SQL_TESTS}"
	sql_test_bin="$runtime_dir/server-sql-test"
	run_step 1200 "the server SQL proof" env HAYCHAT_DATABASE_SQL_TEST=1 odin test server \
		-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
		-define:ODIN_TEST_FANCY=false \
		-define:ODIN_TEST_THREADS=1 \
		-define:ODIN_TEST_NAMES="$SQL_TESTS" \
		-keep-executable \
		-out:"$sql_test_bin"

	# A failed assertion ends its test, not the run (#80): the same binary again, with its first
	# test failing while it holds the migration lock, must end by itself with a non-zero status,
	# name that test as the only failure, and still pass every later test (each takes the lock).
	# That is the whole suite again: about 100 s on a busy machine. The runner orders tests by
	# name, so the failing one must sort first.
	echo "==> [live] checking that a failed SQL test fails the run and names itself"
	# sed reads the whole list: head would close the pipe early, and with pipefail a sort that
	# was still writing then ended the script (exit 141).
	first_sql_test=$(tr ',' '\n' <<<"$SQL_TESTS" | LC_ALL=C sort | sed -n 1p)
	if [[ "$first_sql_test" != "$SQL_FAILURE_TEST" ]]; then
		echo "Expected $SQL_FAILURE_TEST to sort first, found $first_sql_test" >&2
		exit 1
	fi
	sql_failure_log="$runtime_dir/sql-failure.log"
	sql_failure_status=0
	run_step 600 "the failing SQL test check" env HAYCHAT_DATABASE_SQL_TEST=1 \
		HAYCHAT_DATABASE_SQL_TEST_FAIL=1 "$sql_test_bin" >"$sql_failure_log" 2>&1 ||
		sql_failure_status=$?
	if [[ $sql_failure_status -eq 0 || $sql_failure_status -eq 124 ||
		$sql_failure_status -eq 137 ]] ||
		! grep -Fq " 1 test failed." "$sql_failure_log" ||
		! grep -Eq "^ - ${SQL_FAILURE_TEST}[[:space:]]" "$sql_failure_log" ||
		! grep -Fq "failing on purpose" "$sql_failure_log" ||
		grep -Fq "left undone" "$sql_failure_log"; then
		echo "Expected only $SQL_FAILURE_TEST to fail, and the run to exit (status" \
			"$sql_failure_status):" >&2
		cat "$sql_failure_log" >&2
		exit 1
	fi
	echo "==> [live] the failed SQL test ended only itself (status $sql_failure_status):" \
		"$(grep -F "Finished " "$sql_failure_log")"

	# The operator helpers of deploy/sql (protocol 25, #43): create-invite.sql prints a grouped
	# Crockford base32 code whose sha256 is the only thing stored, and set-registration-mode.sql
	# switches the mode (and back, so nothing after this sees a closed server).
	echo "==> [live] checking deploy/sql/create-invite.sql and set-registration-mode.sql"
	invite_code=$(live_psql -v uses=2 -v days=1 -v note='live proof' \
		-f deploy/sql/create-invite.sql | tail -n 1)
	symbol='[0-9A-HJKMNP-TV-Z]'
	if [[ ! "$invite_code" =~ ^($symbol{4}-){7}$symbol{4}$ ]]; then
		echo "Expected a grouped Crockford base32 code, got '$invite_code'" >&2
		exit 1
	fi
	alphabet=0123456789ABCDEFGHJKMNPQRSTVWXYZ
	bits=""
	for ((index = 0; index < ${#invite_code}; index++)); do
		char=${invite_code:index:1}
		[[ "$char" == "-" ]] && continue
		prefix=${alphabet%%"$char"*}
		value=${#prefix}
		for ((bit = 4; bit >= 0; bit--)); do
			bits+=$(((value >> bit) & 1))
		done
	done
	code_hex=""
	for ((index = 0; index < 160; index += 8)); do
		code_hex+=$(printf '%02x' "$((2#${bits:index:8}))")
	done
	code_hash=$(printf "$(sed 's/../\\x&/g' <<<"$code_hex")" | sha256sum | cut -d' ' -f1)
	stored=$(live_psql -tA -c "SELECT max_uses || ':' || note || ':' || (expires_at IS NOT NULL) \
		FROM invites WHERE code_hash = decode('$code_hash', 'hex')")
	if [[ "$stored" != "2:live proof:true" ]]; then
		echo "Expected the code's sha256 stored with its limits, got '$stored'" >&2
		exit 1
	fi
	live_psql -v mode=invite -f deploy/sql/set-registration-mode.sql >/dev/null
	mode=$(live_psql -tA -c "SELECT registration_mode FROM server_settings")
	live_psql -v mode=open -f deploy/sql/set-registration-mode.sql >/dev/null
	if [[ "$mode" != "2" ]] || live_psql -v mode=closed -f deploy/sql/set-registration-mode.sql \
		>/dev/null 2>&1; then
		echo "Expected set-registration-mode.sql to set invite and refuse 'closed' (got $mode)" >&2
		exit 1
	fi
	# new-history-id.sql (protocol 53, #85): another name for the history, and nothing else.
	history="SELECT encode(history_id, 'hex') || ':' || registration_mode FROM server_settings"
	history_before=$(live_psql -tA -c "$history")
	live_psql -f deploy/sql/new-history-id.sql >/dev/null 2>&1
	history_after=$(live_psql -tA -c "$history")
	if [[ ! "$history_after" =~ ^[0-9a-f]{32}:1$ || "$history_after" == "$history_before" ]]; then
		echo "Expected a new history name, got '$history_after' after '$history_before'" >&2
		exit 1
	fi
	echo "==> [live] the deploy SQL helpers work (the code is stored only as its sha256)"
fi

# A server that cannot start must exit non-zero (systemd Restart=on-failure and scripts depend
# on it) after printing a [Startup] line (what wait_for_server_ready and ./dev.sh look for).
# Nothing listens on port 1, so the database connect fails before any listener starts and this
# second server never meets the running one.
if [[ "$run_startup_failure" == true ]]; then
	echo "==> [live] checking that a failed startup exits with status 1"
	failed_log="$runtime_dir/failed-startup.log"
	failed_status=0
	HAYCHAT_DATABASE_PORT=1 HAYCHAT_LOG_DIR="$runtime_dir/failed-startup-logs" \
		timeout --kill-after=10 60 "$plain_server_bin" >"$failed_log" 2>&1 || failed_status=$?
	if [[ $failed_status -ne 1 ]] || ! grep -aFq "[Startup]" "$failed_log"; then
		echo "Expected a failed startup to print [Startup] and exit 1, got $failed_status" >&2
		cat "$failed_log" >&2 || true
		exit 1
	fi
fi

echo "==> [live] passed"
