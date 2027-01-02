/*
 * HayChat's PipeWire screen capture wrapper (#89 design 8.2, #210): the consumer side of a
 * screen cast stream the xdg-desktop-portal handed out (OpenPipeWireRemote's socket and
 * Start's node ID). client/screencast loads it at runtime (libhaychat-screencast.so), so the
 * client starts without PipeWire; this library links libpipewire-0.3 itself. Linux only.
 *
 * PipeWire's stream API negotiates with SPA pods, which are built with C macros and inline
 * functions; this wrapper keeps them behind a small fixed ABI. Change it only together with
 * HCS_ABI_VERSION, client/screencast's binding and deploy/build-linux-screencast.sh's export
 * list.
 *
 * Negotiation: raw video in BGRx, RGBx, BGRA, RGBA or NV12 (HCS_FORMAT_*, the same numbers
 * as libhaychat-video's HCV_FORMAT_*), or, when the producer has none of these, xRGB_210LE,
 * xBGR_210LE, ARGB_210LE or ABGR_210LE (10 bits per colour, #429), at most
 * max_width x max_height, in shared memory (MemFd or MemPtr) only: no DMA-BUF is offered (no
 * modifiers in the format, no DmaBuf in the buffer types), so a producer that has only DMA-BUF
 * fails the link and the stream ends with an error. Each delivered buffer is copied out of
 * PipeWire on its thread into a triple buffer (the newest wins), and one with 10 bits per colour
 * is brought down to 8 by that copy, so the caller sees it as BGRX or RGBX;
 * hcs_stream_next_frame lends the newest copy to the caller.
 */
#ifndef HAYCHAT_SCREENCAST_H
#define HAYCHAT_SCREENCAST_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HCS_ABI_VERSION 2

/* Pixel formats, by byte order in memory (the X forms ignore the fourth byte). */
#define HCS_FORMAT_NV12 1
#define HCS_FORMAT_BGRA 3
#define HCS_FORMAT_RGBA 4
#define HCS_FORMAT_BGRX 5
#define HCS_FORMAT_RGBX 6

/* hcs_stream_state. */
#define HCS_STATE_CONNECTING 0
#define HCS_STATE_STREAMING 1
/* The producer went away: the user stopped sharing, the window closed, the remote closed. */
#define HCS_STATE_ENDED 2
#define HCS_STATE_ERROR 3

typedef struct HcsStream HcsStream;

typedef struct HcsStreamConfig {
	/* A connected PipeWire socket (the portal's OpenPipeWireRemote). The stream owns it from
	 * hcs_stream_open on, also when the open fails. */
	int32_t fd;
	/* The node to connect to (the portal's Start streams). */
	uint32_t node_id;
	/* The frame rate offered as the default, 1..120. */
	int32_t fps;
	/* The largest picture accepted, 16..8192 on each side. */
	int32_t max_width;
	int32_t max_height;
	int32_t reserved[3];
} HcsStreamConfig;

/* One copied picture, lent until the next hcs_stream_next_frame that returns 1, or close.
 * Packed formats use planes[0] only; NV12 has Y in planes[0] and UV in planes[1]. */
typedef struct HcsFrame {
	int32_t format;
	int32_t width;
	int32_t height;
	int32_t reserved;
	const uint8_t *planes[2];
	int32_t strides[2];
	/* Counts the pictures copied out of PipeWire, from 1. */
	uint64_t sequence;
} HcsFrame;

typedef struct HcsStats {
	/* Buffers PipeWire delivered, pictures copied, and buffers skipped: empty (no picture,
	 * e.g. a cursor-only update), corrupted, or unusable (unmapped, out of bounds, too large). */
	uint64_t buffers;
	uint64_t frames;
	uint64_t skipped_empty;
	uint64_t skipped_corrupted;
	uint64_t skipped_invalid;
	/* Formats negotiated (more than one: the producer changed size or format). */
	uint64_t format_changes;
	/* The format of the copied pictures and the negotiated size (0 before negotiation). */
	int32_t format;
	int32_t width;
	int32_t height;
	int32_t reserved;
} HcsStats;

/* HCS_ABI_VERSION of the built library. */
int32_t hcs_abi_version(void);

/* The libpipewire version the library runs against. */
const char *hcs_pipewire_version(void);

/* Connects to config->fd and starts the stream to config->node_id. NULL on failure, with the
 * reason in error (NUL-terminated, error_size bytes at most). */
HcsStream *hcs_stream_open(const HcsStreamConfig *config, char *error, int32_t error_size);

/* Waits up to timeout_ms (0: does not wait) for a picture newer than the last one returned.
 * Returns 1 and fills frame with it, 0 when none came (frame is untouched; the last picture
 * stays lent), or -1 when the stream ended or failed (hcs_stream_state says why). */
int32_t hcs_stream_next_frame(HcsStream *stream, HcsFrame *frame, int32_t timeout_ms);

/* HCS_STATE_*, with the reason for ENDED and ERROR in error (NUL-terminated; may be NULL). */
int32_t hcs_stream_state(HcsStream *stream, char *error, int32_t error_size);

void hcs_stream_stats(HcsStream *stream, HcsStats *stats);

/* Brings a picture with 10 bits per colour down to 8 as the stream's copy does; for the tests.
 * spa_format is PipeWire's number (enum spa_video_format). Returns the HCS_FORMAT_* of
 * destination, or 0 (nothing written) when spa_format is not one of the four. */
int32_t hcs_convert_10_bit(uint32_t spa_format, uint8_t *destination,
	int32_t destination_stride, const uint8_t *source, int32_t source_stride, int32_t width,
	int32_t height);

/* Disconnects and frees everything; safe with NULL. */
void hcs_stream_close(HcsStream *stream);

#ifdef __cplusplus
}
#endif

#endif
