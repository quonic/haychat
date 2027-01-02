# HayChat Documentation

## Using HayChat

| Document | For |
| --- | --- |
| [tester-guide.md](tester-guide.md) | Testers: getting the client, connecting, voice, video and screen sharing, what to try, and reporting problems |
| [user-guide.md](user-guide.md) | Every screen and control of the client: settings, server settings, connection status, context menus, files (attaching, saving, encryption), voice, video and screen sharing, encryption keys, their backup and the messages kept on the device, and administration (removing files, storage) |
| [client-configuration.md](client-configuration.md) | The client's `config.json`: where it lives and every key; key backups, key stores and the message cache |
| [voice-linux-audio.md](voice-linux-audio.md) | Linux: echo cancellation and noise suppression for voice through PipeWire (WebRTC echo canceller, WirePlumber smart filters, RNNoise, DeepFilterNet, EasyEffects) |

## Running a Server

| Document | For |
| --- | --- |
| [deploy/README.md](../deploy/README.md) | Running a server for real users: the server image, quadlet units, first-time setup, firewall, backups and their restore order (database first, then attachments), attachment storage and its SQL helpers, upgrades, and release builds |
| [server-configuration.md](server-configuration.md) | Every `HAYCHAT_*` environment variable (attachment limits included), startup exit status, schema migrations, and the `[Status]` log line |
| [rooms-and-accounts.md](rooms-and-accounts.md) | The rules the server enforces for accounts, display names, registration (invite codes, approval, restricted accounts), roles, rooms and room permissions, attachments (Attach files, who may download, what is kept) and their moderation, admin actions, direct messages, editing and deleting messages, and unread counts |
| [SECURITY.md](../SECURITY.md) | How to report a security bug, what HayChat protects, its known limits, and what counts as a security bug |

## Developing HayChat

| Document | For |
| --- | --- |
| [building.md](building.md) | Building from source without containers: `./build.sh` (Linux, and the Windows client cross-built) and `build.ps1` (Windows), the pinned Odin release in `odin/`, the packages each distribution needs, and running the result |
| [development.md](development.md) | The podman dev environment (`./dev.sh`), checks, the dev pod, client dependencies, and CI |
| [windows-vm.md](windows-vm.md) | Windows Server 2025, Windows 10 and Windows 11 VMs for trying the Windows client by hand from a Linux host (`dev/windows-vm.sh`): making it, running programs on its desktop, its sound that never reaches the host, and what it cannot show |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | How to contribute: branches, code style, pull requests |
| [AGENTS.md](../AGENTS.md) | What a coding agent is told before it starts |
| [agent-text.md](agent-text.md) | Which text for coding agents earned its place, measured, and how to measure again |
| [protocol.md](protocol.md) | Transport encryption, what each protocol version added, attachments (transfers, files on messages, the encrypted file format, moderation, lifecycle), and the end-to-end encryption primitives in `common/e2ee.odin` |
| [server-networking.md](server-networking.md) | The server's threads, IPC queues, and network loop |
| [testing-harness.md](testing-harness.md) | The headless client (`client --headless`), voice, video, attachment and picture test commands, GUI automation (`client --ui-script`), the picture and video source checks (`client --picture-check`, `--screen-check`), and the live proofs (`./dev.sh live --admin`, `--registration`, `--attachments`, …) |
| [voice-manual-test.md](voice-manual-test.md) | Measuring voice on real audio devices with PipeWire, and the Windows checklist for voice, links and the URL scheme, and the profile and key backups |
| [video-manual-test.md](video-manual-test.md) | Video on real devices and desktops: the camera probe (`client --camera-probe`) and virtual PipeWire cameras (`dev/video-camera-check.sh`), screen sharing through the Wayland portal (GNOME, KDE, wlroots), on X11 and on Windows through DXGI (`client --screen-check`, `client --video-capture-check`, the private-PipeWire container check), the checklists for each, and the measurements (`dev/video-measure.sh`: CPU per stream, latency, loss, bitrate and the relay) with the numbers behind the defaults |
| [e2ee-measurements.md](e2ee-measurements.md) | What end-to-end encryption costs: the crypto and key store benches (`HAYCHAT_CRYPTO_BENCH=1`), the size assertions, the live measurement (`./dev.sh live --e2ee-measure`, `dev/e2ee-measure.sh`) and the post-quantum round's numbers: the baseline, each package's, the round's result against its budgets (After, protocol 40), what a sign-in with pinned contacts costs (protocol 43, `dev/e2ee-signin-measure.sh`), and what the message cache costs (#85, `dev/message-cache-measure.sh`) |
| [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) | Third-party code, libraries and fonts in each release artifact, with their licences |

## Plans and History

[plan/](plan/) holds design documents and the plans of past work rounds. They record decisions
and their reasons at the time they were written and are not kept up to date; the documents above
describe the current state.

| Document | Contents |
| --- | --- |
| [plan/2026-10-assessment.md](plan/2026-10-assessment.md) | Codebase assessment, October 2026 |
| [plan/2026-11-05-user-testing-readiness.md](plan/2026-11-05-user-testing-readiness.md) | Readiness plan for the first tester round |
| [plan/voice-rooms-design.md](plan/voice-rooms-design.md) | Voice rooms design (audio, codec, wire format, relay) |
| [plan/2026-11-05-after-first-testers.md](plan/2026-11-05-after-first-testers.md) | Work after the first tester round: migrations, read state, voice |
| [plan/2026-11-14-admin-settings-menus.md](plan/2026-11-14-admin-settings-menus.md) | Admin interface, per-server settings, and context menus |
| [plan/e2ee-design.md](plan/e2ee-design.md) | End-to-end encryption design (direct messages, room access modes, encrypted rooms, voice) |
| [plan/e2ee-voice-design.md](plan/e2ee-voice-design.md) | End-to-end encrypted voice in encrypted rooms (E6, protocol 21) |
| [plan/2026-11-14-e2ee-implementation.md](plan/2026-11-14-e2ee-implementation.md) | The packages that built end-to-end encryption, their order and numbering (E0-E6) |
| [plan/2026-11-18-roles-and-registration.md](plan/2026-11-18-roles-and-registration.md) | Roles and permissions, room permissions, and registration with invite codes (#43, protocols 23-25) |
| [plan/2026-11-19-file-attachments.md](plan/2026-11-19-file-attachments.md) | File attachments design: storage, transfer, access checks, client-side encryption, moderation (#118; F1-F5, protocols 26-28), with the round's status and follow-ups |
| [plan/2026-11-19-message-edit-delete.md](plan/2026-11-19-message-edit-delete.md) | Editing and deleting messages: signed edits and deletes, tombstones, edit history, admin moderation (#76; M1-M3) |
| [plan/2026-11-25-wasapi-communications-capture.md](plan/2026-11-25-wasapi-communications-capture.md) | Spike: Windows capture in the communications category (WASAPI), the `wasapi-probe` tool, and the no double processing rules for the in-app noise suppression and echo canceller (#172) |
| [plan/2026-11-29-video-and-screen-sharing.md](plan/2026-11-29-video-and-screen-sharing.md) | Video and screen sharing in voice rooms: wire and transport, the SFU relay, admin limits and bandwidth adaptation, encryption, capture, the VP9 codec wrapper, the client engine and placements-based UI (#89; V-A to V-I, all merged: see its status note) |
| [plan/2026-12-04-post-quantum.md](plan/2026-12-04-post-quantum.md) | Post-quantum key agreement: hybrid X25519 + ML-KEM-768 in the transport handshake and the envelope key wrap, key bundle v2, split envelope delivery, performance budgets and measurements (Q0-Q4) |
| [plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md) | Several devices per account: the signed device list, the account key locked with a passphrase, adding a computer with a key backup, removing a lost one and undoing what it did in encrypted rooms, one key wrap per device, copies of a profile that become devices, and why devices come before the weekly key change (#85) and MLS (#268) (#86; MD1-MD6, of which MD1 and MD2 are built; its rules can be run in `dev/tools/device-model`) |
| [plan/2026-12-24-forward-secrecy.md](plan/2026-12-24-forward-secrecy.md) | Forward secrecy for chat: named encryption keys, the encrypted message cache, sync, the rules for deleting chain keys and encryption keys, weekly key rotation, server retention, a hybrid double ratchet for direct messages, several devices of an account, backups, and what a user can lose (#85; F0-F6, with the device packages of #86 between F3 and F4; the message cache of F1 is built) |
| [plan/2026-12-24-image-previews.md](plan/2026-12-24-image-previews.md) | Pictures in the chat (#142): why not SDL3_image, the decoders, one locked-down decoder process per picture and what the two sides send, the Windows trial, limits, automatic loading, caching, the size in the message reference, the interface, playing GIFs and what they cost, the maintainer's decisions, and the packages (I0-I8) |
| [plan/2026-12-30-private-sign-in.md](plan/2026-12-30-private-sign-in.md) | A sign-in that does not show who signs in (#290 step 2, protocol 56): the order of the messages, every field and whether it is sealed, what is signed and how the keys are made, what each side knows at each step, the attacks, costs, padding and other versions |
| [plan/2027-01-02-shared-sound.md](plan/2027-01-02-shared-sound.md) | The sound of a shared screen (#226): what was tried on PipeWire and Windows so that the others' voices never come back (`dev/tools/shared-sound-probe-*.c`), the third stream kind in the video channel, the film's echo at the sharer and what the echo canceller makes of it, sound and picture together, encryption, limits, the interface, the maintainer's decisions, and the packages (S-A to S-G); S-A (the server's part), S-B (sending and playing, without a capture) and S-E (the interface and the kept settings) are built |
