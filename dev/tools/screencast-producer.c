/*
 * A stand-in for a compositor's screen cast stream (#210), for
 * dev/screencast-pipewire-check.sh only: a PipeWire Video/Source node that sends a known
 * picture (left half red, right half blue, a white 16x16 square at the top left) in BGRx,
 * RGBx, NV12 or a format with 10 bits per colour (#429), in shared memory or (to prove the
 * consumer refuses it) only as DMA-BUF. With --also it offers a second format, after the first,
 * and sends the one that was negotiated. It can change its size after some frames (as a resized
 * window or a monitor's mode change does) and stop after some frames (as a compositor does when
 * the user stops sharing).
 *
 * Usage: screencast-producer [--size WxH] [--format FORMAT] [--also FORMAT] [--fps N]
 *                            [--resize-after N --resize WxH] [--stop-after N]
 *                            [--dmabuf-only] [--name NODE_NAME]
 * FORMAT: BGRx, RGBx, NV12, xRGB_210LE, xBGR_210LE, ARGB_210LE or ABGR_210LE.
 * Prints "node_id=N" on stdout once the node exists, and its states on stderr.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <spa/pod/builder.h>
#include <spa/utils/result.h>

static const struct {
	const char *name;
	uint32_t format;
} FORMATS[] = {
	{"BGRx", SPA_VIDEO_FORMAT_BGRx},
	{"RGBx", SPA_VIDEO_FORMAT_RGBx},
	{"NV12", SPA_VIDEO_FORMAT_NV12},
	{"xRGB_210LE", SPA_VIDEO_FORMAT_xRGB_210LE},
	{"xBGR_210LE", SPA_VIDEO_FORMAT_xBGR_210LE},
	{"ARGB_210LE", SPA_VIDEO_FORMAT_ARGB_210LE},
	{"ABGR_210LE", SPA_VIDEO_FORMAT_ABGR_210LE},
};

static uint32_t format_by_name(const char *name) {
	for (size_t index = 0; index < SPA_N_ELEMENTS(FORMATS); index++) {
		if (strcmp(FORMATS[index].name, name) == 0) {
			return FORMATS[index].format;
		}
	}
	return SPA_VIDEO_FORMAT_UNKNOWN;
}

static const char *format_name(uint32_t format) {
	for (size_t index = 0; index < SPA_N_ELEMENTS(FORMATS); index++) {
		if (FORMATS[index].format == format) {
			return FORMATS[index].name;
		}
	}
	return "unknown";
}

struct producer {
	struct pw_main_loop *loop;
	struct pw_stream *stream;
	struct spa_hook listener;
	struct spa_source *timer;
	struct spa_video_info_raw format;
	/* The format of the pictures: the offered one, then the negotiated one. */
	uint32_t spa_format;
	/* Offered after it (--also), or SPA_VIDEO_FORMAT_UNKNOWN. */
	uint32_t also_format;
	uint32_t width, height, fps;
	uint32_t resize_width, resize_height;
	uint64_t resize_after, stop_after, frames;
	int dmabuf_only, resized, printed_id;
	int32_t stride;
};

static const struct spa_pod *build_format(struct spa_pod_builder *b, struct producer *p,
	uint32_t format, uint32_t width, uint32_t height) {
	struct spa_rectangle size = SPA_RECTANGLE(width, height);
	struct spa_fraction rate = SPA_FRACTION(p->fps, 1);
	return spa_pod_builder_add_object(b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
		SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
		SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
		SPA_FORMAT_VIDEO_format, SPA_POD_Id(format),
		SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&size),
		SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&rate));
}

/* One pixel of a packed format, full or no light per colour. */
static uint32_t packed_pixel(uint32_t format, int r, int g, int b) {
	switch (format) {
	case SPA_VIDEO_FORMAT_xRGB_210LE:
	case SPA_VIDEO_FORMAT_ARGB_210LE:
		return 3u << 30 | (r ? 1023u << 20 : 0) | (g ? 1023u << 10 : 0) | (b ? 1023u : 0);
	case SPA_VIDEO_FORMAT_xBGR_210LE:
	case SPA_VIDEO_FORMAT_ABGR_210LE:
		return 3u << 30 | (b ? 1023u << 20 : 0) | (g ? 1023u << 10 : 0) | (r ? 1023u : 0);
	case SPA_VIDEO_FORMAT_RGBx:
		return 255u << 24 | (b ? 255u << 16 : 0) | (g ? 255u << 8 : 0) | (r ? 255u : 0);
	default:
		return 255u << 24 | (r ? 255u << 16 : 0) | (g ? 255u << 8 : 0) | (b ? 255u : 0);
	}
}

static void fill(struct producer *p, uint8_t *data) {
	uint32_t width = p->format.size.width, height = p->format.size.height;
	if (p->spa_format == SPA_VIDEO_FORMAT_NV12) {
		/* Luma of red (81) and blue (41), neutral chroma, the square white (235). */
		for (uint32_t y = 0; y < height; y++) {
			uint8_t *row = data + (size_t)y * (size_t)p->stride;
			for (uint32_t x = 0; x < width; x++) {
				row[x] = (x < 16 && y < 16) ? 235 : (x < width / 2 ? 81 : 41);
			}
		}
		memset(data + (size_t)p->stride * height, 128, (size_t)p->stride * ((height + 1) / 2));
		return;
	}
	uint32_t white = packed_pixel(p->spa_format, 1, 1, 1);
	uint32_t red = packed_pixel(p->spa_format, 1, 0, 0);
	uint32_t blue = packed_pixel(p->spa_format, 0, 0, 1);
	for (uint32_t y = 0; y < height; y++) {
		uint32_t *row = (uint32_t *)(data + (size_t)y * (size_t)p->stride);
		for (uint32_t x = 0; x < width; x++) {
			row[x] = (x < 16 && y < 16) ? white : (x < width / 2 ? red : blue);
		}
	}
}

static void on_process(void *data) {
	struct producer *p = data;
	struct pw_buffer *buffer = pw_stream_dequeue_buffer(p->stream);
	if (buffer == NULL) {
		return;
	}
	struct spa_data *d = &buffer->buffer->datas[0];
	if (d->data != NULL && p->format.size.width > 0) {
		fill(p, d->data);
		size_t size = (size_t)p->stride * p->format.size.height;
		if (p->spa_format == SPA_VIDEO_FORMAT_NV12) {
			size += (size_t)p->stride * ((p->format.size.height + 1) / 2);
		}
		d->chunk->offset = 0;
		d->chunk->size = (uint32_t)size;
		d->chunk->stride = p->stride;
		d->chunk->flags = 0;
	}
	pw_stream_queue_buffer(p->stream, buffer);
	p->frames++;
	if (p->resize_after > 0 && p->frames == p->resize_after && !p->resized) {
		p->resized = 1;
		uint8_t pod[1024];
		struct spa_pod_builder b = SPA_POD_BUILDER_INIT(pod, sizeof(pod));
		const struct spa_pod *params[1] = {
			build_format(&b, p, p->spa_format, p->resize_width, p->resize_height),
		};
		fprintf(stderr, "producer: resizing to %ux%u\n", p->resize_width, p->resize_height);
		pw_stream_update_params(p->stream, params, 1);
	}
	if (p->stop_after > 0 && p->frames >= p->stop_after) {
		fprintf(stderr, "producer: stopping after %llu frames\n",
			(unsigned long long)p->frames);
		pw_main_loop_quit(p->loop);
	}
}

static void on_timeout(void *data, uint64_t expirations) {
	struct producer *p = data;
	(void)expirations;
	pw_stream_trigger_process(p->stream);
}

static void on_state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state,
	const char *error) {
	struct producer *p = data;
	(void)old;
	fprintf(stderr, "producer: %s%s%s\n", pw_stream_state_as_string(state),
		error != NULL ? ": " : "", error != NULL ? error : "");
	if (!p->printed_id && pw_stream_get_node_id(p->stream) != SPA_ID_INVALID) {
		p->printed_id = 1;
		printf("node_id=%u\n", pw_stream_get_node_id(p->stream));
		fflush(stdout);
	}
	struct timespec timeout = {0, 1}, interval = {0, 1000000000L / p->fps};
	switch (state) {
	case PW_STREAM_STATE_STREAMING:
		pw_loop_update_timer(pw_main_loop_get_loop(p->loop), p->timer, &timeout, &interval,
			false);
		break;
	case PW_STREAM_STATE_ERROR:
		pw_main_loop_quit(p->loop);
		break;
	default:
		pw_loop_update_timer(pw_main_loop_get_loop(p->loop), p->timer, NULL, NULL, false);
		break;
	}
}

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
	struct producer *p = data;
	if (id != SPA_PARAM_Format || param == NULL) {
		return;
	}
	spa_format_video_raw_parse(param, &p->format);
	p->spa_format = p->format.format;
	uint32_t width = p->format.size.width;
	p->stride = p->spa_format == SPA_VIDEO_FORMAT_NV12 ? (int32_t)SPA_ROUND_UP_N(width, 4)
		: (int32_t)(width * 4);
	uint32_t size = (uint32_t)p->stride * p->format.size.height;
	if (p->spa_format == SPA_VIDEO_FORMAT_NV12) {
		size += (uint32_t)p->stride * ((p->format.size.height + 1) / 2);
	}
	fprintf(stderr, "producer: format %s %ux%u stride %d\n", format_name(p->spa_format),
		width, p->format.size.height, p->stride);
	uint8_t pod[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(pod, sizeof(pod));
	int types = p->dmabuf_only ? (1 << SPA_DATA_DmaBuf)
		: (1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr);
	const struct spa_pod *params[1] = {
		spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
			SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
			SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
			SPA_PARAM_BUFFERS_size, SPA_POD_Int((int32_t)size),
			SPA_PARAM_BUFFERS_stride, SPA_POD_Int(p->stride),
			SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(types)),
	};
	pw_stream_update_params(p->stream, params, 1);
}

static const struct pw_stream_events stream_events = {
	PW_VERSION_STREAM_EVENTS,
	.state_changed = on_state_changed,
	.param_changed = on_param_changed,
	.process = on_process,
};

static int parse_size(const char *text, uint32_t *width, uint32_t *height) {
	return sscanf(text, "%ux%u", width, height) == 2 && *width >= 16 && *height >= 16;
}

static void on_signal(void *data, int signal_number) {
	struct producer *p = data;
	(void)signal_number;
	pw_main_loop_quit(p->loop);
}

int main(int argc, char **argv) {
	struct producer p = {
		.spa_format = SPA_VIDEO_FORMAT_BGRx,
		.also_format = SPA_VIDEO_FORMAT_UNKNOWN,
		.width = 640,
		.height = 360,
		.fps = 30,
	};
	const char *name = "haychat-test-screen";
	for (int index = 1; index < argc; index++) {
		const char *arg = argv[index];
		const char *value = index + 1 < argc ? argv[index + 1] : "";
		int ok = 1;
		if (strcmp(arg, "--size") == 0) {
			ok = parse_size(value, &p.width, &p.height);
		} else if (strcmp(arg, "--resize") == 0) {
			ok = parse_size(value, &p.resize_width, &p.resize_height);
		} else if (strcmp(arg, "--format") == 0) {
			p.spa_format = format_by_name(value);
			ok = p.spa_format != SPA_VIDEO_FORMAT_UNKNOWN;
		} else if (strcmp(arg, "--also") == 0) {
			p.also_format = format_by_name(value);
			ok = p.also_format != SPA_VIDEO_FORMAT_UNKNOWN;
		} else if (strcmp(arg, "--fps") == 0) {
			p.fps = (uint32_t)atoi(value);
			ok = p.fps >= 1 && p.fps <= 120;
		} else if (strcmp(arg, "--resize-after") == 0) {
			p.resize_after = strtoull(value, NULL, 10);
		} else if (strcmp(arg, "--stop-after") == 0) {
			p.stop_after = strtoull(value, NULL, 10);
		} else if (strcmp(arg, "--name") == 0) {
			name = value;
		} else if (strcmp(arg, "--dmabuf-only") == 0) {
			p.dmabuf_only = 1;
			continue;
		} else {
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "screencast-producer: bad argument %s %s\n", arg, value);
			return 2;
		}
		index++;
	}
	if (p.resize_after > 0 && p.resize_width == 0) {
		fprintf(stderr, "screencast-producer: --resize-after needs --resize\n");
		return 2;
	}
	pw_init(&argc, &argv);
	p.loop = pw_main_loop_new(NULL);
	pw_loop_add_signal(pw_main_loop_get_loop(p.loop), SIGINT, on_signal, &p);
	pw_loop_add_signal(pw_main_loop_get_loop(p.loop), SIGTERM, on_signal, &p);
	p.timer = pw_loop_add_timer(pw_main_loop_get_loop(p.loop), on_timeout, &p);
	p.stream = pw_stream_new_simple(pw_main_loop_get_loop(p.loop), "haychat-test-screen",
		pw_properties_new(PW_KEY_MEDIA_CLASS, "Video/Source", PW_KEY_NODE_NAME, name,
			PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Source", NULL),
		&stream_events, &p);
	uint8_t pod[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(pod, sizeof(pod));
	const struct spa_pod *params[2] = {build_format(&b, &p, p.spa_format, p.width, p.height)};
	uint32_t param_count = 1;
	if (p.also_format != SPA_VIDEO_FORMAT_UNKNOWN) {
		params[param_count++] = build_format(&b, &p, p.also_format, p.width, p.height);
	}
	int result = pw_stream_connect(p.stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
		PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS, params, param_count);
	if (result < 0) {
		fprintf(stderr, "screencast-producer: cannot connect: %s\n", spa_strerror(result));
		return 1;
	}
	pw_main_loop_run(p.loop);
	pw_stream_destroy(p.stream);
	pw_main_loop_destroy(p.loop);
	pw_deinit();
	return 0;
}
