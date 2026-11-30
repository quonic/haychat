package server

import "../common"

// The router's side of video (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md
// 5.1). For now (V-A) it hands each session's video keys to the network thread and announces
// the default settings; the video control messages are answered "Unsupported message type" by
// the dispatch's default case. V-B adds streams, subscriptions, the allocator and the stored
// settings (MainRouterState.videoSettings).

// The settings ServerAuthSuccess.video announces. V-B loads them from server_settings; until
// then every server runs on V12's defaults.
MainRouterState_videoSettings :: proc(state: ^MainRouterState) -> common.VideoSettings {
	_ = state
	return common.VIDEO_SETTINGS_DEFAULT
}

// Moves a session's video halves to the network thread right after its NetworkVoiceSessionOpen.
// send and receive are wiped here, and the local message copy after it is queued, so the queued
// message is the only copy until the VideoRelay takes it over (as for voice).
MainRouterState_sendVideoSessionOpen :: proc(
	pm: ^ProcessManager,
	peerID: u32,
	userID: int,
	sessionID: common.SessionID,
	send: ^common.ChannelSendState,
	receive: ^common.VideoReceiveState,
) {
	msg := NetworkVideoSessionOpen {
		peerId    = peerID,
		userId    = userID,
		sessionID = sessionID,
		send      = send^,
		receive   = receive^,
	}
	common.ChannelSendState_wipe(send)
	common.VideoReceiveState_wipe(receive)
	IPC_Server_send(&pm.config.networkSocket, pm.config.networkFd, msg)
	common.ChannelSendState_wipe(&msg.send)
	common.VideoReceiveState_wipe(&msg.receive)
}
