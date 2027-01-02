/*
 * HayChat's PipeWire screen capture wrapper; see haychat_screencast.h.
 *
 * Threads: PipeWire runs its callbacks on the stream's own thread loop (pw_thread_loop). They
 * copy each newest buffer into the back slot of a triple buffer and swap it with the ready
 * slot under `lock`; hcs_stream_next_frame (the capture thread) swaps the ready slot into the
 * front slot it lends out. Allocation happens only when a slot must grow (the first picture
 * and size changes).
 */
#define _GNU_SOURCE
#include "haychat_screencast.h"

#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <pipewire/pipewire.h>
#include <spa/buffer/meta.h>
#include <spa/param/video/format-utils.h>
#include <spa/pod/builder.h>
#include <spa/utils/result.h>

#define HCS_EXPORT __attribute__((visibility("default")))
#define HCS_ERROR_SIZE 256
#define HCS_MIN_SIZE 16
#define HCS_MAX_SIZE 8192
#define HCS_MAX_FPS 120

typedef struct HcsSlot {
	uint8_t *data;
	size_t capacity;
	int32_t format;
	int32_t width;
	int32_t height;
	int32_t strides[2];
	/* Byte offset of the second plane (NV12). */
	size_t plane1;
	uint64_t sequence;
} HcsSlot;

struct HcsStream {
	struct pw_thread_loop *loop;
	struct pw_context *context;
	struct pw_core *core;
	struct pw_stream *stream;
	struct pw_registry *registry;
	struct spa_hook core_listener;
	struct spa_hook stream_listener;
	struct spa_hook registry_listener;
	uint32_t node_id;
	int32_t fps;
	int32_t max_width;
	int32_t max_height;

	/* Only the PipeWire thread touches these. */
	uint32_t spa_format;
	/* What the copied pictures have (HCS_FORMAT_*). */
	int32_t format;
	int32_t width;
	int32_t height;
	int streamed;

	/* The triple buffer: back (PipeWire thread), ready (shared), front (lent out). */
	HcsSlot slots[3];
	HcsSlot *back;
	HcsSlot *ready;
	HcsSlot *front;

	pthread_mutex_t lock;
	pthread_cond_t changed;
	/* Under lock. */
	int ready_new;
	int32_t state;
	char error[HCS_ERROR_SIZE];
	HcsStats stats;
	uint64_t next_sequence;
};

static void copy_text(char *buffer, int32_t size, const char *text) {
	if (buffer == NULL || size <= 0) {
		return;
	}
	snprintf(buffer, (size_t)size, "%s", text != NULL ? text : "");
}

/* Ends the stream (under lock): the first reason wins. */
static void end_locked(HcsStream *s, int32_t state, const char *format, ...) {
	if (s->state == HCS_STATE_ENDED || s->state == HCS_STATE_ERROR) {
		return;
	}
	s->state = state;
	va_list args;
	va_start(args, format);
	vsnprintf(s->error, sizeof(s->error), format, args);
	va_end(args);
	pthread_cond_broadcast(&s->changed);
}

static void end_stream(HcsStream *s, int32_t state, const char *reason) {
	pthread_mutex_lock(&s->lock);
	end_locked(s, state, "%s", reason);
	pthread_mutex_unlock(&s->lock);
}

static int is_10_bit(uint32_t format) {
	return format == SPA_VIDEO_FORMAT_xRGB_210LE || format == SPA_VIDEO_FORMAT_xBGR_210LE ||
		format == SPA_VIDEO_FORMAT_ARGB_210LE || format == SPA_VIDEO_FORMAT_ABGR_210LE;
}

/* The format of the copied picture; 0 for one that is not supported. */
static int32_t hcs_format_from_spa(uint32_t format) {
	switch (format) {
	case SPA_VIDEO_FORMAT_BGRx:
	/* SPA names these from the highest bit: B has the lowest, so it is first in memory. */
	case SPA_VIDEO_FORMAT_xRGB_210LE:
	case SPA_VIDEO_FORMAT_ARGB_210LE:
		return HCS_FORMAT_BGRX;
	case SPA_VIDEO_FORMAT_RGBx:
	case SPA_VIDEO_FORMAT_xBGR_210LE:
	case SPA_VIDEO_FORMAT_ABGR_210LE:
		return HCS_FORMAT_RGBX;
	case SPA_VIDEO_FORMAT_BGRA:
		return HCS_FORMAT_BGRA;
	case SPA_VIDEO_FORMAT_RGBA:
		return HCS_FORMAT_RGBA;
	case SPA_VIDEO_FORMAT_NV12:
		return HCS_FORMAT_NV12;
	default:
		return 0;
	}
}

/* ── Format negotiation ─────────────────────────────────────────── */

#define HCS_ENUM_FORMATS 2

/* One EnumFormat with the 8-bit formats, and one with the 10-bit formats after it: PipeWire
 * takes the first that the producer can match, whatever order the producer offers. */
static const struct spa_pod *build_enum_format(struct spa_pod_builder *b, const HcsStream *s,
	int ten_bit) {
	struct spa_rectangle default_size = SPA_RECTANGLE(
		(uint32_t)SPA_MIN(1920, s->max_width), (uint32_t)SPA_MIN(1080, s->max_height));
	struct spa_rectangle min_size = SPA_RECTANGLE(1, 1);
	struct spa_rectangle max_size =
		SPA_RECTANGLE((uint32_t)s->max_width, (uint32_t)s->max_height);
	struct spa_fraction default_rate = SPA_FRACTION((uint32_t)s->fps, 1);
	/* Screen producers mostly offer 0/1 (variable) with a maximum; any rate is accepted and
	 * the capture thread paces the frames itself. */
	struct spa_fraction min_rate = SPA_FRACTION(0, 1);
	struct spa_fraction max_rate = SPA_FRACTION(360, 1);
	struct spa_pod_frame frame;
	spa_pod_builder_push_object(b, &frame, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat);
	spa_pod_builder_add(b, SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
		SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw), 0);
	if (ten_bit) {
		spa_pod_builder_add(b, SPA_FORMAT_VIDEO_format,
			SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_xRGB_210LE, SPA_VIDEO_FORMAT_xRGB_210LE,
				SPA_VIDEO_FORMAT_xBGR_210LE, SPA_VIDEO_FORMAT_ARGB_210LE,
				SPA_VIDEO_FORMAT_ABGR_210LE),
			0);
	} else {
		spa_pod_builder_add(b, SPA_FORMAT_VIDEO_format,
			SPA_POD_CHOICE_ENUM_Id(6, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx,
				SPA_VIDEO_FORMAT_RGBx, SPA_VIDEO_FORMAT_BGRA, SPA_VIDEO_FORMAT_RGBA,
				SPA_VIDEO_FORMAT_NV12),
			0);
	}
	/* No SPA_FORMAT_VIDEO_modifier: without one the producer must use shared memory. */
	spa_pod_builder_add(b, SPA_FORMAT_VIDEO_size,
		SPA_POD_CHOICE_RANGE_Rectangle(&default_size, &min_size, &max_size),
		SPA_FORMAT_VIDEO_framerate,
		SPA_POD_CHOICE_RANGE_Fraction(&default_rate, &min_rate, &max_rate), 0);
	return spa_pod_builder_pop(b, &frame);
}

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
	HcsStream *s = data;
	if (id != SPA_PARAM_Format || param == NULL) {
		return;
	}
	uint32_t media_type = 0, media_subtype = 0;
	if (spa_format_parse(param, &media_type, &media_subtype) < 0 ||
		media_type != SPA_MEDIA_TYPE_video || media_subtype != SPA_MEDIA_SUBTYPE_raw) {
		end_stream(s, HCS_STATE_ERROR, "the screen stream is not raw video");
		return;
	}
	struct spa_video_info_raw info;
	spa_zero(info);
	if (spa_format_video_raw_parse(param, &info) < 0) {
		end_stream(s, HCS_STATE_ERROR, "the screen stream's format could not be read");
		return;
	}
	int32_t format = hcs_format_from_spa(info.format);
	if (format == 0) {
		end_stream(s, HCS_STATE_ERROR, "the screen stream offered an unsupported pixel format");
		return;
	}
	if (info.size.width < 1 || info.size.height < 1 ||
		info.size.width > (uint32_t)s->max_width || info.size.height > (uint32_t)s->max_height) {
		end_stream(s, HCS_STATE_ERROR, "the screen stream's size is out of range");
		return;
	}
	s->spa_format = info.format;
	s->format = format;
	s->width = (int32_t)info.size.width;
	s->height = (int32_t)info.size.height;
	pthread_mutex_lock(&s->lock);
	s->stats.format_changes++;
	s->stats.format = format;
	s->stats.width = s->width;
	s->stats.height = s->height;
	pthread_mutex_unlock(&s->lock);

	uint8_t buffer[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
	const struct spa_pod *params[3];
	/* Shared memory only: MemFd (between processes) or MemPtr, mapped by PipeWire. */
	params[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
		SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 16),
		SPA_PARAM_BUFFERS_dataType,
		SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)));
	params[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
		SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
		SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header)));
	params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
		SPA_PARAM_META_type, SPA_POD_Id(SPA_META_VideoCrop),
		SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_region)));
	pw_stream_update_params(s->stream, params, 3);
}

/* ── Buffers ────────────────────────────────────────────────────── */

static int slot_reserve(HcsSlot *slot, size_t size) {
	if (slot->capacity >= size) {
		return 1;
	}
	uint8_t *data = realloc(slot->data, size);
	if (data == NULL) {
		return 0;
	}
	slot->data = data;
	slot->capacity = size;
	return 1;
}

static void count_skip(HcsStream *s, uint64_t *counter) {
	pthread_mutex_lock(&s->lock);
	(*counter)++;
	pthread_mutex_unlock(&s->lock);
}

/* Whether rows of row_bytes at offset with stride fit in a mapping of maxsize bytes. */
static int rows_fit(size_t offset, int64_t stride, int32_t rows, size_t row_bytes,
	size_t maxsize) {
	if (stride < (int64_t)row_bytes || rows < 1) {
		return 0;
	}
	size_t last = offset + (size_t)stride * (size_t)(rows - 1) + row_bytes;
	return last >= offset && last <= maxsize;
}

static void copy_rows(uint8_t *destination, size_t destination_stride, const uint8_t *source,
	size_t source_stride, size_t row_bytes, int32_t rows) {
	for (int32_t row = 0; row < rows; row++) {
		memcpy(destination + (size_t)row * destination_stride,
			source + (size_t)row * source_stride, row_bytes);
	}
}

/* copy_rows for pixels with 10 bits per colour: each keeps its highest 8, which gives back
 * exactly an 8-bit colour that was widened to 10. The fourth byte is 255: nothing reads the
 * alpha of a screen. Kept free of branches so that the compiler uses vector instructions. */
static void copy_rows_10_bit(uint8_t *restrict destination, size_t destination_stride,
	const uint8_t *restrict source, size_t source_stride, int32_t width, int32_t rows) {
	for (int32_t row = 0; row < rows; row++) {
		uint8_t *restrict to = destination + (size_t)row * destination_stride;
		const uint8_t *restrict from = source + (size_t)row * source_stride;
		for (size_t x = 0; x < (size_t)width; x++) {
			uint32_t pixel;
			memcpy(&pixel, from + x * 4, 4);
			pixel = 0xff000000u | (pixel >> 6 & 0xff0000u) | (pixel >> 4 & 0xff00u) |
				(pixel >> 2 & 0xffu);
			memcpy(to + x * 4, &pixel, 4);
		}
	}
}

/* Copies one buffer into the back slot; 1 when a picture was copied. */
static int copy_buffer(HcsStream *s, struct spa_buffer *buffer) {
	if (buffer->n_datas < 1 || s->format == 0) {
		count_skip(s, &s->stats.skipped_invalid);
		return 0;
	}
	struct spa_meta_header *header =
		spa_buffer_find_meta_data(buffer, SPA_META_Header, sizeof(*header));
	struct spa_data *d = &buffer->datas[0];
	if ((header != NULL && (header->flags & SPA_META_HEADER_FLAG_CORRUPTED)) ||
		(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) {
		count_skip(s, &s->stats.skipped_corrupted);
		return 0;
	}
	if (d->chunk->size == 0) {
		count_skip(s, &s->stats.skipped_empty);
		return 0;
	}
	if ((d->type != SPA_DATA_MemFd && d->type != SPA_DATA_MemPtr) || d->data == NULL) {
		count_skip(s, &s->stats.skipped_invalid);
		return 0;
	}
	int32_t x = 0, y = 0, width = s->width, height = s->height;
	struct spa_meta_region *crop =
		spa_buffer_find_meta_data(buffer, SPA_META_VideoCrop, sizeof(*crop));
	if (crop != NULL && spa_meta_region_is_valid(crop) && crop->region.position.x >= 0 &&
		crop->region.position.y >= 0 &&
		(int64_t)crop->region.position.x + crop->region.size.width <= s->width &&
		(int64_t)crop->region.position.y + crop->region.size.height <= s->height) {
		x = crop->region.position.x;
		y = crop->region.position.y;
		width = (int32_t)crop->region.size.width;
		height = (int32_t)crop->region.size.height;
	}
	int nv12 = s->format == HCS_FORMAT_NV12;
	if (nv12) {
		/* Chroma is subsampled: crop on even coordinates. */
		x &= ~1;
		y &= ~1;
	}
	if (width < HCS_MIN_SIZE || height < HCS_MIN_SIZE) {
		count_skip(s, &s->stats.skipped_invalid);
		return 0;
	}
	size_t pixel_bytes = nv12 ? 1 : 4;
	size_t row_bytes = (size_t)width * pixel_bytes;
	int64_t stride = d->chunk->stride > 0 ? (int64_t)d->chunk->stride
		: (int64_t)s->width * (int64_t)pixel_bytes;
	size_t offset = d->chunk->offset;
	size_t start = offset + (size_t)y * (size_t)stride + (size_t)x * pixel_bytes;
	if (!rows_fit(start, stride, height, row_bytes, d->maxsize)) {
		count_skip(s, &s->stats.skipped_invalid);
		return 0;
	}
	const uint8_t *uv = NULL;
	int64_t uv_stride = 0;
	int32_t uv_rows = (height + 1) / 2;
	size_t uv_bytes = (size_t)((width + 1) / 2) * 2;
	if (nv12) {
		/* UV in its own data block, or after Y in the same one. */
		const struct spa_data *uv_data = buffer->n_datas >= 2 ? &buffer->datas[1] : d;
		if (uv_data->data == NULL) {
			count_skip(s, &s->stats.skipped_invalid);
			return 0;
		}
		uv_stride = uv_data->chunk->stride > 0 ? uv_data->chunk->stride : stride;
		size_t uv_offset = buffer->n_datas >= 2
			? uv_data->chunk->offset
			: offset + (size_t)stride * (size_t)s->height;
		size_t uv_start = uv_offset + (size_t)(y / 2) * (size_t)uv_stride + (size_t)x;
		if (!rows_fit(uv_start, uv_stride, uv_rows, uv_bytes, uv_data->maxsize)) {
			count_skip(s, &s->stats.skipped_invalid);
			return 0;
		}
		uv = (const uint8_t *)uv_data->data + uv_start;
	}
	HcsSlot *slot = s->back;
	size_t y_size = row_bytes * (size_t)height;
	size_t size = y_size + (nv12 ? uv_bytes * (size_t)uv_rows : 0);
	if (!slot_reserve(slot, size)) {
		end_stream(s, HCS_STATE_ERROR, "out of memory");
		return 0;
	}
	const uint8_t *pixels = (const uint8_t *)d->data + start;
	if (is_10_bit(s->spa_format)) {
		copy_rows_10_bit(slot->data, row_bytes, pixels, (size_t)stride, width, height);
	} else {
		copy_rows(slot->data, row_bytes, pixels, (size_t)stride, row_bytes, height);
	}
	slot->plane1 = 0;
	slot->strides[1] = 0;
	if (nv12) {
		copy_rows(slot->data + y_size, uv_bytes, uv, (size_t)uv_stride, uv_bytes, uv_rows);
		slot->plane1 = y_size;
		slot->strides[1] = (int32_t)uv_bytes;
	}
	slot->format = s->format;
	slot->width = width;
	slot->height = height;
	slot->strides[0] = (int32_t)row_bytes;
	return 1;
}

static void on_process(void *data) {
	HcsStream *s = data;
	struct pw_buffer *newest = NULL, *next;
	uint64_t delivered = 0;
	/* Only the newest buffer matters; older ones go straight back. */
	while ((next = pw_stream_dequeue_buffer(s->stream)) != NULL) {
		if (newest != NULL) {
			pw_stream_queue_buffer(s->stream, newest);
		}
		newest = next;
		delivered++;
	}
	if (newest == NULL) {
		return;
	}
	int copied = copy_buffer(s, newest->buffer);
	pw_stream_queue_buffer(s->stream, newest);
	pthread_mutex_lock(&s->lock);
	s->stats.buffers += delivered;
	if (copied) {
		s->stats.frames++;
		s->back->sequence = ++s->next_sequence;
		HcsSlot *ready = s->ready;
		s->ready = s->back;
		s->back = ready;
		s->ready_new = 1;
		pthread_cond_broadcast(&s->changed);
	}
	pthread_mutex_unlock(&s->lock);
}

static void on_state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state,
	const char *error) {
	HcsStream *s = data;
	(void)old;
	switch (state) {
	case PW_STREAM_STATE_ERROR:
		pthread_mutex_lock(&s->lock);
		end_locked(s, HCS_STATE_ERROR, "the screen stream failed (%s)",
			error != NULL ? error : "unknown error");
		pthread_mutex_unlock(&s->lock);
		break;
	case PW_STREAM_STATE_UNCONNECTED:
		if (s->streamed) {
			end_stream(s, HCS_STATE_ENDED, "the screen share stopped");
		} else {
			end_stream(s, HCS_STATE_ERROR, "the screen stream could not connect");
		}
		break;
	case PW_STREAM_STATE_STREAMING:
		s->streamed = 1;
		pthread_mutex_lock(&s->lock);
		if (s->state == HCS_STATE_CONNECTING) {
			s->state = HCS_STATE_STREAMING;
			pthread_cond_broadcast(&s->changed);
		}
		pthread_mutex_unlock(&s->lock);
		break;
	case PW_STREAM_STATE_CONNECTING:
	case PW_STREAM_STATE_PAUSED:
		break;
	}
}

static const struct pw_stream_events stream_events = {
	PW_VERSION_STREAM_EVENTS,
	.state_changed = on_state_changed,
	.param_changed = on_param_changed,
	.process = on_process,
};

static void on_core_error(void *data, uint32_t id, int seq, int res, const char *message) {
	HcsStream *s = data;
	(void)seq;
	if (id != PW_ID_CORE) {
		return;
	}
	if (res == -EPIPE) {
		end_stream(s, HCS_STATE_ENDED, "the screen share's PipeWire connection closed");
		return;
	}
	pthread_mutex_lock(&s->lock);
	end_locked(s, HCS_STATE_ERROR, "PipeWire error (%s)",
		message != NULL ? message : spa_strerror(res));
	pthread_mutex_unlock(&s->lock);
}

static const struct pw_core_events core_events = {
	PW_VERSION_CORE_EVENTS,
	.error = on_core_error,
};

/* The producer's node going away ends the share: the stream itself only pauses when its link
 * goes, and would wait for a new one forever. */
static void on_global_remove(void *data, uint32_t id) {
	HcsStream *s = data;
	if (id == s->node_id) {
		end_stream(s, HCS_STATE_ENDED, "the screen share stopped");
	}
}

static const struct pw_registry_events registry_events = {
	PW_VERSION_REGISTRY_EVENTS,
	.global_remove = on_global_remove,
};

/* ── API ────────────────────────────────────────────────────────── */

HCS_EXPORT int32_t hcs_abi_version(void) {
	return HCS_ABI_VERSION;
}

HCS_EXPORT const char *hcs_pipewire_version(void) {
	return pw_get_library_version();
}

HCS_EXPORT HcsStream *hcs_stream_open(const HcsStreamConfig *config, char *error,
	int32_t error_size) {
	copy_text(error, error_size, "");
	if (config == NULL || config->fd < 0) {
		copy_text(error, error_size, "no PipeWire connection");
		return NULL;
	}
	int fd = config->fd;
	if (config->fps < 1 || config->fps > HCS_MAX_FPS || config->max_width < HCS_MIN_SIZE ||
		config->max_width > HCS_MAX_SIZE || config->max_height < HCS_MIN_SIZE ||
		config->max_height > HCS_MAX_SIZE) {
		close(fd);
		copy_text(error, error_size, "invalid screen stream settings");
		return NULL;
	}
	HcsStream *s = calloc(1, sizeof(*s));
	if (s == NULL) {
		close(fd);
		copy_text(error, error_size, "out of memory");
		return NULL;
	}
	s->fps = config->fps;
	s->max_width = config->max_width;
	s->max_height = config->max_height;
	s->back = &s->slots[0];
	s->ready = &s->slots[1];
	s->front = &s->slots[2];
	s->state = HCS_STATE_CONNECTING;
	pthread_mutex_init(&s->lock, NULL);
	pthread_condattr_t attributes;
	pthread_condattr_init(&attributes);
	pthread_condattr_setclock(&attributes, CLOCK_MONOTONIC);
	pthread_cond_init(&s->changed, &attributes);
	pthread_condattr_destroy(&attributes);

	pw_init(NULL, NULL);
	s->loop = pw_thread_loop_new("haychat-screen", NULL);
	if (s->loop == NULL) {
		close(fd);
		copy_text(error, error_size, "cannot create PipeWire's thread loop");
		hcs_stream_close(s);
		return NULL;
	}
	s->context = pw_context_new(pw_thread_loop_get_loop(s->loop), NULL, 0);
	if (s->context == NULL) {
		close(fd);
		copy_text(error, error_size, "cannot create a PipeWire context");
		hcs_stream_close(s);
		return NULL;
	}
	if (pw_thread_loop_start(s->loop) < 0) {
		close(fd);
		copy_text(error, error_size, "cannot start PipeWire's thread loop");
		hcs_stream_close(s);
		return NULL;
	}
	pw_thread_loop_lock(s->loop);
	/* The core owns fd from here on, also when connecting fails. */
	s->core = pw_context_connect_fd(s->context, fd, NULL, 0);
	if (s->core == NULL) {
		int saved = errno;
		pw_thread_loop_unlock(s->loop);
		snprintf(error, (size_t)SPA_MAX(error_size, 0), "cannot connect to PipeWire (%s)",
			strerror(saved));
		hcs_stream_close(s);
		return NULL;
	}
	pw_core_add_listener(s->core, &s->core_listener, &core_events, s);
	s->node_id = config->node_id;
	s->registry = pw_core_get_registry(s->core, PW_VERSION_REGISTRY, 0);
	if (s->registry != NULL) {
		pw_registry_add_listener(s->registry, &s->registry_listener, &registry_events, s);
	}
	s->stream = pw_stream_new(s->core, "HayChat screen share",
		pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
			PW_KEY_MEDIA_ROLE, "Screen", NULL));
	if (s->stream == NULL) {
		pw_thread_loop_unlock(s->loop);
		copy_text(error, error_size, "cannot create a PipeWire stream");
		hcs_stream_close(s);
		return NULL;
	}
	pw_stream_add_listener(s->stream, &s->stream_listener, &stream_events, s);
	uint8_t buffer[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
	const struct spa_pod *params[HCS_ENUM_FORMATS];
	params[0] = build_enum_format(&b, s, 0);
	params[1] = build_enum_format(&b, s, 1);
	/* The portal's node ID as the target (what portal clients do; the remote only shows the
	 * shared node). */
	int result = pw_stream_connect(s->stream, PW_DIRECTION_INPUT, config->node_id,
		PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params,
		HCS_ENUM_FORMATS);
	pw_thread_loop_unlock(s->loop);
	if (result < 0) {
		snprintf(error, (size_t)SPA_MAX(error_size, 0),
			"cannot connect the screen stream (%s)", spa_strerror(result));
		hcs_stream_close(s);
		return NULL;
	}
	return s;
}

static void deadline_after(struct timespec *deadline, int32_t timeout_ms) {
	clock_gettime(CLOCK_MONOTONIC, deadline);
	deadline->tv_sec += timeout_ms / 1000;
	deadline->tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
	if (deadline->tv_nsec >= 1000000000L) {
		deadline->tv_sec += 1;
		deadline->tv_nsec -= 1000000000L;
	}
}

HCS_EXPORT int32_t hcs_stream_next_frame(HcsStream *s, HcsFrame *frame, int32_t timeout_ms) {
	if (s == NULL || frame == NULL) {
		return -1;
	}
	pthread_mutex_lock(&s->lock);
	if (!s->ready_new && timeout_ms > 0 &&
		(s->state == HCS_STATE_CONNECTING || s->state == HCS_STATE_STREAMING)) {
		struct timespec deadline;
		deadline_after(&deadline, timeout_ms);
		while (!s->ready_new &&
			(s->state == HCS_STATE_CONNECTING || s->state == HCS_STATE_STREAMING)) {
			if (pthread_cond_timedwait(&s->changed, &s->lock, &deadline) == ETIMEDOUT) {
				break;
			}
		}
	}
	int32_t result = 0;
	if (s->state == HCS_STATE_ENDED || s->state == HCS_STATE_ERROR) {
		result = -1;
	} else if (s->ready_new) {
		HcsSlot *front = s->front;
		s->front = s->ready;
		s->ready = front;
		s->ready_new = 0;
		const HcsSlot *slot = s->front;
		memset(frame, 0, sizeof(*frame));
		frame->format = slot->format;
		frame->width = slot->width;
		frame->height = slot->height;
		frame->planes[0] = slot->data;
		frame->strides[0] = slot->strides[0];
		if (slot->format == HCS_FORMAT_NV12) {
			frame->planes[1] = slot->data + slot->plane1;
			frame->strides[1] = slot->strides[1];
		}
		frame->sequence = slot->sequence;
		result = 1;
	}
	pthread_mutex_unlock(&s->lock);
	return result;
}

HCS_EXPORT int32_t hcs_stream_state(HcsStream *s, char *error, int32_t error_size) {
	if (s == NULL) {
		copy_text(error, error_size, "no stream");
		return HCS_STATE_ERROR;
	}
	pthread_mutex_lock(&s->lock);
	int32_t state = s->state;
	copy_text(error, error_size, s->error);
	pthread_mutex_unlock(&s->lock);
	return state;
}

HCS_EXPORT void hcs_stream_stats(HcsStream *s, HcsStats *stats) {
	if (stats == NULL) {
		return;
	}
	memset(stats, 0, sizeof(*stats));
	if (s == NULL) {
		return;
	}
	pthread_mutex_lock(&s->lock);
	*stats = s->stats;
	pthread_mutex_unlock(&s->lock);
}

HCS_EXPORT int32_t hcs_convert_10_bit(uint32_t spa_format, uint8_t *destination,
	int32_t destination_stride, const uint8_t *source, int32_t source_stride, int32_t width,
	int32_t height) {
	if (!is_10_bit(spa_format)) {
		return 0;
	}
	copy_rows_10_bit(destination, (size_t)destination_stride, source, (size_t)source_stride,
		width, height);
	return hcs_format_from_spa(spa_format);
}

HCS_EXPORT void hcs_stream_close(HcsStream *s) {
	if (s == NULL) {
		return;
	}
	if (s->loop != NULL) {
		pw_thread_loop_lock(s->loop);
		if (s->stream != NULL) {
			spa_hook_remove(&s->stream_listener);
			pw_stream_disconnect(s->stream);
			pw_stream_destroy(s->stream);
			s->stream = NULL;
		}
		if (s->registry != NULL) {
			spa_hook_remove(&s->registry_listener);
			pw_proxy_destroy((struct pw_proxy *)s->registry);
			s->registry = NULL;
		}
		if (s->core != NULL) {
			spa_hook_remove(&s->core_listener);
			pw_core_disconnect(s->core);
			s->core = NULL;
		}
		pw_thread_loop_unlock(s->loop);
		pw_thread_loop_stop(s->loop);
	}
	if (s->context != NULL) {
		pw_context_destroy(s->context);
	}
	if (s->loop != NULL) {
		pw_thread_loop_destroy(s->loop);
	}
	for (int index = 0; index < 3; index++) {
		free(s->slots[index].data);
	}
	pthread_cond_destroy(&s->changed);
	pthread_mutex_destroy(&s->lock);
	free(s);
}
