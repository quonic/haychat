# Internals

How the parts of HayChat work and why they are the way they are. This was the text of the
`AGENTS.md` files until December 2026, when it was too much for every session to read
([agent-text.md](../agent-text.md)); it is kept as it was, one file for each topic. What it says
must or must not be done is partly held by `dev/lint.sh`, by types and by tests; where the text and
the code disagree, the code is right.

## Both sides

- [Testing](testing.md)
- [Development Environment](development-environment.md)
- [Architecture](architecture.md)
- [Chat Protocol And Ownership](protocol-and-ownership.md)

## Client

- [Admin UI](client/admin-ui.md)
- [Attachments UI](client/attachments-ui.md)
- [Attachments](client/attachments.md)
- [Context Menus](client/context-menus.md)
- [Dev Workflow](client/dev-workflow.md)
- [Direct Messages](client/direct-messages.md)
- [Encrypted Direct Messages](client/encrypted-direct-messages.md)
- [Encrypted Room Messages](client/encrypted-room-messages.md)
- [Encrypted Rooms](client/encrypted-rooms.md)
- [Encrypted Voice](client/encrypted-voice.md)
- [Encryption Keys](client/encryption-keys.md)
- [Key Backups](client/key-backups.md)
- [Message Cache](client/message-cache.md)
- [Message Edits](client/message-edits.md)
- [Message Reports](client/message-reports.md)
- [Message Sync](client/message-sync.md)
- [Multi-Channel Client](client/multi-channel-client.md)
- [Pictures](client/pictures.md)
- [Read State](client/read-state.md)
- [Refused Messages](client/refused-messages.md)
- [Registration](client/registration.md)
- [Roles](client/roles.md)
- [Room Access and Members](client/room-access-and-members.md)
- [Room Management (Admins)](client/room-management-admins.md)
- [Room Permissions](client/room-permissions.md)
- [Server Settings](client/server-settings.md)
- [Settings Files](client/settings-files.md)
- [Transport Channels](client/transport-channels.md)
- [Video Engine](client/video-engine.md)
- [Video Networking and State](client/video-networking-and-state.md)
- [Video UI](client/video-ui.md)
- [Voice Engine](client/voice-engine.md)
- [Voice Rooms](client/voice-rooms.md)
- [Voice UI and Settings](client/voice-ui-and-settings.md)

## Server

- [Attachments](server/attachments.md)
- [Database Change Notifications](server/database-change-notifications.md)
- [Database Connection](server/database-connection.md)
- [Dev Workflow](server/dev-workflow.md)
- [Multi-Channel Server](server/multi-channel-server.md)
- [Network Thread And IPC](server/network-thread-and-ipc.md)
- [Schema Migrations](server/schema-migrations.md)
- [Transport Channels](server/transport-channels.md)
- [Video](server/video.md)
- [Voice Rooms](server/voice-rooms.md)
