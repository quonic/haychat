/*
 * haychat_video: see haychat_video.h.
 *
 * VP9 is encoded for real-time calls: one pass, no lag, constant bitrate, error resilient, and
 * temporal layers in libvpx's "bypass" SVC mode, where this file chooses each frame's layer and
 * references (VP8_EFLAG_NO_REF_* / NO_UPD_*), so the layer, layer-sync and discardable flags
 * it reports are exactly the structure it asked for. L1T3, period 4, as in WebRTC:
 *
 *   position 0  TL0  refs LAST         updates LAST
 *   position 1  TL2  refs LAST         updates nothing   sync, discardable
 *   position 2  TL1  refs LAST         updates GOLDEN    sync
 *   position 3  TL2  refs LAST, GOLDEN updates nothing   discardable
 *
 * A keyframe (forced, the first frame, or after a restart) starts the period again.
 *
 * Copyright (c) 2026 the HayChat authors. Same licence as HayChat (see LICENSE).
 */
#include "haychat_video.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <vpx/vp8cx.h>
#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>
#include <vpx/vpx_encoder.h>

#include <libyuv/convert.h>
#include <libyuv/planar_functions.h>
#include <libyuv/scale.h>
#include <libyuv/version.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <unistd.h>
#endif

#define HCV_MIN_SIZE 16
#define HCV_MAX_SIZE 8192
#define HCV_MAX_THREADS 4
#define HCV_TIMEBASE 90000
#define HCV_ERROR_SIZE 256

struct HcvEncoder {
	vpx_codec_ctx_t codec;
	vpx_codec_enc_cfg_t cfg;
	HcvEncoderConfig config;
	int initialised;
	/* Frames since the last keyframe; picks the position in the layer period. */
	uint64_t framesSinceKeyframe;
	int forceNextKeyframe;
	char error[HCV_ERROR_SIZE];
};

struct HcvDecoder {
	vpx_codec_ctx_t codec;
	char error[HCV_ERROR_SIZE];
};

static void copyError(char *error, int32_t errorSize, const char *text) {
	if (error != NULL && errorSize > 0) {
		snprintf(error, (size_t)errorSize, "%s", text);
	}
}

static int cpuCount(void) {
#ifdef _WIN32
	SYSTEM_INFO info;
	GetSystemInfo(&info);
	return (int)info.dwNumberOfProcessors;
#else
	long count = sysconf(_SC_NPROCESSORS_ONLN);
	return count > 0 ? (int)count : 1;
#endif
}

static int threadCount(int32_t requested) {
	int threads = requested > 0 ? requested : cpuCount();
	if (threads > HCV_MAX_THREADS) {
		threads = HCV_MAX_THREADS;
	}
	return threads < 1 ? 1 : threads;
}

static int floorLog2(int value) {
	int result = 0;
	while (value > 1) {
		value >>= 1;
		result++;
	}
	return result;
}

static int validateConfig(const HcvEncoderConfig *config) {
	if (config == NULL) {
		return 0;
	}
	if (config->kind != HCV_KIND_CAMERA && config->kind != HCV_KIND_SCREEN) {
		return 0;
	}
	if (config->width < HCV_MIN_SIZE || config->width > HCV_MAX_SIZE ||
		config->height < HCV_MIN_SIZE || config->height > HCV_MAX_SIZE) {
		return 0;
	}
	if (config->fps < 1 || config->fps > 120) {
		return 0;
	}
	if (config->targetKbps < 20 || config->targetKbps > 100000) {
		return 0;
	}
	if (config->temporalLayers < 1 || config->temporalLayers > HCV_MAX_TEMPORAL_LAYERS) {
		return 0;
	}
	if (config->threads < 0 || config->cpuUsed < -9 || config->cpuUsed > 9) {
		return 0;
	}
	return 1;
}

/* The cumulative share of the bitrate each temporal layer gets, in percent. */
static void setLayerBitrates(vpx_codec_enc_cfg_t *cfg, int layers, int kbps) {
	static const int shares[HCV_MAX_TEMPORAL_LAYERS][HCV_MAX_TEMPORAL_LAYERS] = {
		{100, 0, 0},
		{60, 100, 0},
		{40, 60, 100},
	};
	cfg->rc_target_bitrate = (unsigned int)kbps;
	memset(cfg->layer_target_bitrate, 0, sizeof(cfg->layer_target_bitrate));
	memset(cfg->ts_target_bitrate, 0, sizeof(cfg->ts_target_bitrate));
	if (layers > 1) {
		for (int layer = 0; layer < layers; layer++) {
			unsigned int rate = (unsigned int)(kbps * shares[layers - 1][layer] / 100);
			cfg->layer_target_bitrate[layer] = rate;
			cfg->ts_target_bitrate[layer] = rate;
		}
	}
}

static int fillEncoderConfig(HcvEncoder *encoder, const HcvEncoderConfig *config) {
	vpx_codec_enc_cfg_t *cfg = &encoder->cfg;
	if (vpx_codec_enc_config_default(vpx_codec_vp9_cx(), cfg, 0) != VPX_CODEC_OK) {
		return 0;
	}
	cfg->g_w = (unsigned int)config->width;
	cfg->g_h = (unsigned int)config->height;
	cfg->g_timebase.num = 1;
	cfg->g_timebase.den = HCV_TIMEBASE;
	cfg->g_threads = (unsigned int)threadCount(config->threads);
	cfg->g_error_resilient = VPX_ERROR_RESILIENT_DEFAULT;
	cfg->g_lag_in_frames = 0;
	cfg->g_pass = VPX_RC_ONE_PASS;
	cfg->rc_end_usage = VPX_CBR;
	cfg->rc_dropframe_thresh = 0;
	cfg->rc_resize_allowed = 0;
	cfg->rc_min_quantizer = config->kind == HCV_KIND_SCREEN ? 4 : 2;
	cfg->rc_max_quantizer = 52;
	cfg->rc_undershoot_pct = 50;
	cfg->rc_overshoot_pct = 50;
	cfg->rc_buf_initial_sz = 500;
	cfg->rc_buf_optimal_sz = 600;
	cfg->rc_buf_sz = 1000;
	/* Keyframes come only when asked for (and on the first frame). */
	cfg->kf_mode = VPX_KF_DISABLED;
	cfg->kf_min_dist = 0;
	cfg->kf_max_dist = 0x7fffffff;
	cfg->ss_number_layers = 1;
	int layers = config->temporalLayers;
	cfg->ts_number_layers = (unsigned int)layers;
	memset(cfg->ts_layer_id, 0, sizeof(cfg->ts_layer_id));
	memset(cfg->ts_rate_decimator, 0, sizeof(cfg->ts_rate_decimator));
	if (layers == 3) {
		cfg->ts_periodicity = 4;
		cfg->ts_layer_id[0] = 0;
		cfg->ts_layer_id[1] = 2;
		cfg->ts_layer_id[2] = 1;
		cfg->ts_layer_id[3] = 2;
		cfg->ts_rate_decimator[0] = 4;
		cfg->ts_rate_decimator[1] = 2;
		cfg->ts_rate_decimator[2] = 1;
	} else if (layers == 2) {
		cfg->ts_periodicity = 2;
		cfg->ts_layer_id[0] = 0;
		cfg->ts_layer_id[1] = 1;
		cfg->ts_rate_decimator[0] = 2;
		cfg->ts_rate_decimator[1] = 1;
	} else {
		cfg->ts_periodicity = 1;
		cfg->ts_rate_decimator[0] = 1;
	}
	cfg->temporal_layering_mode =
		layers > 1 ? VP9E_TEMPORAL_LAYERING_MODE_BYPASS : VP9E_TEMPORAL_LAYERING_MODE_NOLAYERING;
	setLayerBitrates(cfg, layers, config->targetKbps);
	return 1;
}

static void setCodecError(HcvEncoder *encoder, const char *what) {
	const char *detail = vpx_codec_error_detail(&encoder->codec);
	snprintf(encoder->error, sizeof(encoder->error), "%s: %s%s%s", what,
		vpx_codec_error(&encoder->codec), detail != NULL ? " (" : "",
		detail != NULL ? detail : "");
	if (detail != NULL) {
		size_t length = strlen(encoder->error);
		if (length + 1 < sizeof(encoder->error)) {
			encoder->error[length] = ')';
			encoder->error[length + 1] = '\0';
		}
	}
}

#define HCV_CONTROL(encoder, id, value) \
	do { \
		if (vpx_codec_control(&(encoder)->codec, id, value) != VPX_CODEC_OK) { \
			setCodecError(encoder, "vpx_codec_control(" #id ")"); \
			return 0; \
		} \
	} while (0)

static int openEncoder(HcvEncoder *encoder, const HcvEncoderConfig *config) {
	if (!fillEncoderConfig(encoder, config)) {
		snprintf(encoder->error, sizeof(encoder->error), "no default VP9 configuration");
		return 0;
	}
	if (vpx_codec_enc_init(&encoder->codec, vpx_codec_vp9_cx(), &encoder->cfg, 0) !=
		VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_enc_init");
		return 0;
	}
	encoder->initialised = 1;
	encoder->config = *config;
	encoder->framesSinceKeyframe = 0;
	encoder->forceNextKeyframe = 1;

	int screen = config->kind == HCV_KIND_SCREEN;
	int cpuUsed = config->cpuUsed != 0 ? config->cpuUsed : (screen ? 8 : 7);
	int threads = (int)encoder->cfg.g_threads;
	/* Tiles are at least 256 pixels wide; one per thread at most. */
	int tileColumnsLog2 = floorLog2(config->width / 256);
	if (tileColumnsLog2 > floorLog2(threads)) {
		tileColumnsLog2 = floorLog2(threads);
	}
	HCV_CONTROL(encoder, VP8E_SET_CPUUSED, cpuUsed);
	HCV_CONTROL(encoder, VP9E_SET_TUNE_CONTENT,
		screen ? VP9E_CONTENT_SCREEN : VP9E_CONTENT_DEFAULT);
	HCV_CONTROL(encoder, VP9E_SET_ROW_MT, threads > 1 ? 1 : 0);
	HCV_CONTROL(encoder, VP9E_SET_TILE_COLUMNS, tileColumnsLog2);
	HCV_CONTROL(encoder, VP9E_SET_AQ_MODE, 3u);
	HCV_CONTROL(encoder, VP9E_SET_NOISE_SENSITIVITY, 0);
	HCV_CONTROL(encoder, VP8E_SET_STATIC_THRESHOLD, screen ? 1u : 0u);
	HCV_CONTROL(encoder, VP9E_SET_GF_CBR_BOOST_PCT, 0u);
	HCV_CONTROL(encoder, VP9E_SET_FRAME_PARALLEL_DECODING, 0u);
	HCV_CONTROL(encoder, VP9E_SET_FRAME_PERIODIC_BOOST, 0u);
	/* A keyframe may be at most this many percent of an average frame (camera), so it fits
	 * the pacing budget; screens need their detail. */
	HCV_CONTROL(encoder, VP8E_SET_MAX_INTRA_BITRATE_PCT, screen ? 0u : 900u);
	if (config->temporalLayers > 1) {
		HCV_CONTROL(encoder, VP9E_SET_SVC, 1);
		vpx_svc_extra_cfg_t svc;
		memset(&svc, 0, sizeof(svc));
		for (int layer = 0; layer < config->temporalLayers; layer++) {
			svc.max_quantizers[layer] = (int)encoder->cfg.rc_max_quantizer;
			svc.min_quantizers[layer] = (int)encoder->cfg.rc_min_quantizer;
		}
		svc.scaling_factor_num[0] = 1;
		svc.scaling_factor_den[0] = 1;
		HCV_CONTROL(encoder, VP9E_SET_SVC_PARAMETERS, &svc);
	}
	return 1;
}

static void closeEncoder(HcvEncoder *encoder) {
	if (encoder->initialised) {
		vpx_codec_destroy(&encoder->codec);
		encoder->initialised = 0;
	}
}

HCV_EXPORT int32_t hcv_abi_version(void) {
	return HCV_ABI_VERSION;
}

HCV_EXPORT const char *hcv_vpx_version(void) {
	return vpx_codec_version_str();
}

HCV_EXPORT int32_t hcv_yuv_version(void) {
	return LIBYUV_VERSION;
}

HCV_EXPORT HcvEncoder *hcv_encoder_create(const HcvEncoderConfig *config, char *error,
	int32_t errorSize) {
	copyError(error, errorSize, "");
	if (!validateConfig(config)) {
		copyError(error, errorSize, "invalid encoder configuration");
		return NULL;
	}
	HcvEncoder *encoder = (HcvEncoder *)calloc(1, sizeof(HcvEncoder));
	if (encoder == NULL) {
		copyError(error, errorSize, "out of memory");
		return NULL;
	}
	if (!openEncoder(encoder, config)) {
		copyError(error, errorSize, encoder->error);
		closeEncoder(encoder);
		free(encoder);
		return NULL;
	}
	return encoder;
}

HCV_EXPORT int32_t hcv_encoder_reconfigure(HcvEncoder *encoder, const HcvEncoderConfig *config) {
	if (encoder == NULL || !validateConfig(config)) {
		if (encoder != NULL) {
			snprintf(encoder->error, sizeof(encoder->error), "invalid encoder configuration");
		}
		return HCV_ERROR_ARGUMENT;
	}
	const HcvEncoderConfig *old = &encoder->config;
	int restart = !encoder->initialised || old->kind != config->kind ||
		old->width != config->width || old->height != config->height ||
		old->temporalLayers != config->temporalLayers || old->threads != config->threads ||
		old->cpuUsed != config->cpuUsed;
	if (restart) {
		closeEncoder(encoder);
		return openEncoder(encoder, config) ? HCV_OK : HCV_ERROR_CODEC;
	}
	encoder->config.fps = config->fps;
	return hcv_encoder_set_bitrate(encoder, config->targetKbps);
}

HCV_EXPORT int32_t hcv_encoder_set_bitrate(HcvEncoder *encoder, int32_t targetKbps) {
	if (encoder == NULL || !encoder->initialised || targetKbps < 20 || targetKbps > 100000) {
		return HCV_ERROR_ARGUMENT;
	}
	encoder->config.targetKbps = targetKbps;
	setLayerBitrates(&encoder->cfg, encoder->config.temporalLayers, targetKbps);
	if (vpx_codec_enc_config_set(&encoder->codec, &encoder->cfg) != VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_enc_config_set");
		return HCV_ERROR_CODEC;
	}
	return HCV_OK;
}

/* The layer and references of the frame at this position after a keyframe (see the top of
 * this file). */
static void layerForFrame(int layers, uint64_t position, int *temporalID, vpx_enc_frame_flags_t
	*flags, uint32_t *frameFlags) {
	*flags = 0;
	*frameFlags = 0;
	*temporalID = 0;
	if (layers == 3) {
		switch (position % 4) {
		case 0:
			*flags = VP8_EFLAG_NO_REF_GF | VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_GF |
				VP8_EFLAG_NO_UPD_ARF;
			break;
		case 1:
			*temporalID = 2;
			*flags = VP8_EFLAG_NO_REF_GF | VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_LAST |
				VP8_EFLAG_NO_UPD_GF | VP8_EFLAG_NO_UPD_ARF;
			*frameFlags = HCV_FRAME_LAYER_SYNC | HCV_FRAME_DISCARDABLE;
			break;
		case 2:
			*temporalID = 1;
			*flags = VP8_EFLAG_NO_REF_GF | VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_LAST |
				VP8_EFLAG_NO_UPD_ARF;
			*frameFlags = HCV_FRAME_LAYER_SYNC;
			break;
		default:
			*temporalID = 2;
			*flags = VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_LAST | VP8_EFLAG_NO_UPD_GF |
				VP8_EFLAG_NO_UPD_ARF;
			*frameFlags = HCV_FRAME_DISCARDABLE;
			break;
		}
	} else if (layers == 2) {
		if (position % 2 == 0) {
			*flags = VP8_EFLAG_NO_REF_GF | VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_GF |
				VP8_EFLAG_NO_UPD_ARF;
		} else {
			*temporalID = 1;
			*flags = VP8_EFLAG_NO_REF_GF | VP8_EFLAG_NO_REF_ARF | VP8_EFLAG_NO_UPD_LAST |
				VP8_EFLAG_NO_UPD_GF | VP8_EFLAG_NO_UPD_ARF;
			*frameFlags = HCV_FRAME_LAYER_SYNC | HCV_FRAME_DISCARDABLE;
		}
	}
}

HCV_EXPORT int32_t hcv_encoder_encode(HcvEncoder *encoder, const HcvImage *image, int64_t pts,
	int32_t forceKeyframe, HcvEncodedFrameCallback callback, void *userdata) {
	if (encoder == NULL || image == NULL || callback == NULL) {
		return HCV_ERROR_ARGUMENT;
	}
	if (!encoder->initialised) {
		snprintf(encoder->error, sizeof(encoder->error), "the encoder is not open");
		return HCV_ERROR_CODEC;
	}
	if (image->width != encoder->config.width || image->height != encoder->config.height ||
		image->planes[0] == NULL || image->planes[1] == NULL || image->planes[2] == NULL) {
		snprintf(encoder->error, sizeof(encoder->error), "picture is %dx%d, not %dx%d",
			image->width, image->height, encoder->config.width, encoder->config.height);
		return HCV_ERROR_ARGUMENT;
	}
	vpx_image_t raw;
	if (vpx_img_wrap(&raw, VPX_IMG_FMT_I420, (unsigned int)image->width,
		(unsigned int)image->height, 1, (unsigned char *)image->planes[0]) == NULL) {
		snprintf(encoder->error, sizeof(encoder->error), "vpx_img_wrap failed");
		return HCV_ERROR_ARGUMENT;
	}
	for (int plane = 0; plane < 3; plane++) {
		raw.planes[plane] = (unsigned char *)image->planes[plane];
		raw.stride[plane] = image->strides[plane];
	}

	int keyframe = forceKeyframe || encoder->forceNextKeyframe;
	if (keyframe) {
		encoder->framesSinceKeyframe = 0;
	}
	int layers = encoder->config.temporalLayers;
	int temporalID;
	vpx_enc_frame_flags_t flags;
	uint32_t frameFlags;
	layerForFrame(layers, encoder->framesSinceKeyframe, &temporalID, &flags, &frameFlags);
	if (keyframe) {
		flags = VPX_EFLAG_FORCE_KF;
	}
	if (layers > 1) {
		vpx_svc_layer_id_t layerID;
		memset(&layerID, 0, sizeof(layerID));
		layerID.spatial_layer_id = 0;
		layerID.temporal_layer_id = temporalID;
		layerID.temporal_layer_id_per_spatial[0] = temporalID;
		if (vpx_codec_control(&encoder->codec, VP9E_SET_SVC_LAYER_ID, &layerID) !=
			VPX_CODEC_OK) {
			setCodecError(encoder, "vpx_codec_control(VP9E_SET_SVC_LAYER_ID)");
			return HCV_ERROR_CODEC;
		}
	}
	unsigned long duration = (unsigned long)(HCV_TIMEBASE / encoder->config.fps);
	if (vpx_codec_encode(&encoder->codec, &raw, (vpx_codec_pts_t)pts, duration, flags,
		VPX_DL_REALTIME) != VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_encode");
		return HCV_ERROR_CODEC;
	}
	encoder->forceNextKeyframe = 0;
	encoder->framesSinceKeyframe++;

	int32_t delivered = 0;
	vpx_codec_iter_t iterator = NULL;
	const vpx_codec_cx_pkt_t *packet;
	while ((packet = vpx_codec_get_cx_data(&encoder->codec, &iterator)) != NULL) {
		if (packet->kind != VPX_CODEC_CX_FRAME_PKT) {
			continue;
		}
		HcvEncodedFrame frame;
		memset(&frame, 0, sizeof(frame));
		frame.data = (const uint8_t *)packet->data.frame.buf;
		frame.size = (int32_t)packet->data.frame.sz;
		frame.pts = (int64_t)packet->data.frame.pts;
		frame.temporalID = temporalID;
		frame.flags = frameFlags;
		if (packet->data.frame.flags & VPX_FRAME_IS_KEY) {
			frame.flags = HCV_FRAME_KEYFRAME | HCV_FRAME_LAYER_SYNC;
			frame.temporalID = 0;
		}
		callback(userdata, &frame);
		delivered++;
	}
	return delivered;
}

HCV_EXPORT const char *hcv_encoder_error(const HcvEncoder *encoder) {
	return encoder != NULL ? encoder->error : "no encoder";
}

HCV_EXPORT void hcv_encoder_destroy(HcvEncoder *encoder) {
	if (encoder != NULL) {
		closeEncoder(encoder);
		free(encoder);
	}
}

HCV_EXPORT HcvDecoder *hcv_decoder_create(int32_t threads, char *error, int32_t errorSize) {
	copyError(error, errorSize, "");
	HcvDecoder *decoder = (HcvDecoder *)calloc(1, sizeof(HcvDecoder));
	if (decoder == NULL) {
		copyError(error, errorSize, "out of memory");
		return NULL;
	}
	vpx_codec_dec_cfg_t cfg;
	memset(&cfg, 0, sizeof(cfg));
	cfg.threads = (unsigned int)threadCount(threads);
	if (vpx_codec_dec_init(&decoder->codec, vpx_codec_vp9_dx(), &cfg, 0) != VPX_CODEC_OK) {
		char text[HCV_ERROR_SIZE];
		snprintf(text, sizeof(text), "vpx_codec_dec_init: %s", vpx_codec_error(&decoder->codec));
		copyError(error, errorSize, text);
		free(decoder);
		return NULL;
	}
	return decoder;
}

HCV_EXPORT int32_t hcv_decoder_decode(HcvDecoder *decoder, const uint8_t *data, int32_t size,
	HcvImage *out, int32_t *corrupted) {
	if (corrupted != NULL) {
		*corrupted = 0;
	}
	if (decoder == NULL || data == NULL || size <= 0 || out == NULL) {
		return HCV_ERROR_ARGUMENT;
	}
	memset(out, 0, sizeof(*out));
	if (vpx_codec_decode(&decoder->codec, data, (unsigned int)size, NULL, 0) != VPX_CODEC_OK) {
		const char *detail = vpx_codec_error_detail(&decoder->codec);
		snprintf(decoder->error, sizeof(decoder->error), "vpx_codec_decode: %s%s%s",
			vpx_codec_error(&decoder->codec), detail != NULL ? ": " : "",
			detail != NULL ? detail : "");
		return HCV_ERROR_CODEC;
	}
	vpx_codec_iter_t iterator = NULL;
	vpx_image_t *image = NULL;
	vpx_image_t *next;
	while ((next = vpx_codec_get_frame(&decoder->codec, &iterator)) != NULL) {
		image = next;
	}
	if (image == NULL) {
		return 0;
	}
	if (image->fmt != VPX_IMG_FMT_I420) {
		snprintf(decoder->error, sizeof(decoder->error), "unsupported picture format %d",
			(int)image->fmt);
		return HCV_ERROR_FORMAT;
	}
	if (corrupted != NULL) {
		int flag = 0;
		if (vpx_codec_control(&decoder->codec, VP8D_GET_FRAME_CORRUPTED, &flag) ==
			VPX_CODEC_OK) {
			*corrupted = flag != 0;
		}
	}
	for (int plane = 0; plane < 3; plane++) {
		out->planes[plane] = image->planes[plane];
		out->strides[plane] = image->stride[plane];
	}
	out->width = (int32_t)image->d_w;
	out->height = (int32_t)image->d_h;
	return 1;
}

HCV_EXPORT const char *hcv_decoder_error(const HcvDecoder *decoder) {
	return decoder != NULL ? decoder->error : "no decoder";
}

HCV_EXPORT void hcv_decoder_destroy(HcvDecoder *decoder) {
	if (decoder != NULL) {
		vpx_codec_destroy(&decoder->codec);
		free(decoder);
	}
}

static int64_t i420Size(int32_t width, int32_t height) {
	int64_t chromaWidth = (width + 1) / 2;
	int64_t chromaHeight = (height + 1) / 2;
	return (int64_t)width * height + 2 * chromaWidth * chromaHeight;
}

HCV_EXPORT int64_t hcv_convert_scratch_size(int32_t sourceWidth, int32_t sourceHeight) {
	if (sourceWidth <= 0 || sourceHeight <= 0) {
		return 0;
	}
	return i420Size(sourceWidth, sourceHeight);
}

/* Converts source to I420 at its own size into the given planes. */
static int convertSameSize(const HcvSourceImage *s, uint8_t *y, int strideY, uint8_t *u,
	int strideU, uint8_t *v, int strideV) {
	int w = s->width;
	int h = s->height;
	switch (s->format) {
	case HCV_FORMAT_I420:
		return I420Copy(s->planes[0], s->strides[0], s->planes[1], s->strides[1], s->planes[2],
			s->strides[2], y, strideY, u, strideU, v, strideV, w, h);
	case HCV_FORMAT_NV12:
		return NV12ToI420(s->planes[0], s->strides[0], s->planes[1], s->strides[1], y, strideY,
			u, strideU, v, strideV, w, h);
	case HCV_FORMAT_YUY2:
		return YUY2ToI420(s->planes[0], s->strides[0], y, strideY, u, strideU, v, strideV, w, h);
	case HCV_FORMAT_BGRA:
	case HCV_FORMAT_BGRX:
		/* libyuv's "ARGB" is B, G, R, A in memory. */
		return ARGBToI420(s->planes[0], s->strides[0], y, strideY, u, strideU, v, strideV, w, h);
	case HCV_FORMAT_RGBA:
	case HCV_FORMAT_RGBX:
		/* libyuv's "ABGR" is R, G, B, A in memory. */
		return ABGRToI420(s->planes[0], s->strides[0], y, strideY, u, strideU, v, strideV, w, h);
	default:
		return -1;
	}
}

static int sourcePlanesValid(const HcvSourceImage *s) {
	int planes = s->format == HCV_FORMAT_I420 ? 3 : (s->format == HCV_FORMAT_NV12 ? 2 : 1);
	int minimumStride = s->width;
	if (s->format == HCV_FORMAT_YUY2) {
		minimumStride = 2 * s->width;
	} else if (s->format >= HCV_FORMAT_BGRA) {
		minimumStride = 4 * s->width;
	}
	if (s->planes[0] == NULL || s->strides[0] < minimumStride) {
		return 0;
	}
	for (int plane = 1; plane < planes; plane++) {
		int chromaStride = s->format == HCV_FORMAT_NV12 ? 2 * ((s->width + 1) / 2)
			: (s->width + 1) / 2;
		if (s->planes[plane] == NULL || s->strides[plane] < chromaStride) {
			return 0;
		}
	}
	return 1;
}

HCV_EXPORT int32_t hcv_convert_to_i420(const HcvSourceImage *source,
	const HcvI420Buffer *destination, uint8_t *scratch, int64_t scratchSize) {
	if (source == NULL || destination == NULL) {
		return HCV_ERROR_ARGUMENT;
	}
	if (source->format < HCV_FORMAT_I420 || source->format > HCV_FORMAT_RGBX) {
		return HCV_ERROR_FORMAT;
	}
	if (source->width <= 0 || source->height <= 0 || source->width > HCV_MAX_SIZE ||
		source->height > HCV_MAX_SIZE || destination->width <= 0 || destination->height <= 0 ||
		destination->width > HCV_MAX_SIZE || destination->height > HCV_MAX_SIZE) {
		return HCV_ERROR_ARGUMENT;
	}
	if (!sourcePlanesValid(source)) {
		return HCV_ERROR_ARGUMENT;
	}
	int dstChromaWidth = (destination->width + 1) / 2;
	if (destination->planes[0] == NULL || destination->planes[1] == NULL ||
		destination->planes[2] == NULL || destination->strides[0] < destination->width ||
		destination->strides[1] < dstChromaWidth || destination->strides[2] < dstChromaWidth) {
		return HCV_ERROR_ARGUMENT;
	}
	int sameSize = source->width == destination->width && source->height == destination->height;
	if (sameSize) {
		return convertSameSize(source, destination->planes[0], destination->strides[0],
			destination->planes[1], destination->strides[1], destination->planes[2],
			destination->strides[2]) == 0 ? HCV_OK : HCV_ERROR_ARGUMENT;
	}
	const uint8_t *y;
	const uint8_t *u;
	const uint8_t *v;
	int strideY;
	int strideU;
	int strideV;
	if (source->format == HCV_FORMAT_I420) {
		y = source->planes[0];
		u = source->planes[1];
		v = source->planes[2];
		strideY = source->strides[0];
		strideU = source->strides[1];
		strideV = source->strides[2];
	} else {
		if (scratch == NULL || scratchSize < i420Size(source->width, source->height)) {
			return HCV_ERROR_ARGUMENT;
		}
		int chromaWidth = (source->width + 1) / 2;
		int chromaHeight = (source->height + 1) / 2;
		uint8_t *scratchY = scratch;
		uint8_t *scratchU = scratchY + (int64_t)source->width * source->height;
		uint8_t *scratchV = scratchU + (int64_t)chromaWidth * chromaHeight;
		if (convertSameSize(source, scratchY, source->width, scratchU, chromaWidth, scratchV,
			chromaWidth) != 0) {
			return HCV_ERROR_ARGUMENT;
		}
		y = scratchY;
		u = scratchU;
		v = scratchV;
		strideY = source->width;
		strideU = chromaWidth;
		strideV = chromaWidth;
	}
	return I420Scale(y, strideY, u, strideU, v, strideV, source->width, source->height,
		destination->planes[0], destination->strides[0], destination->planes[1],
		destination->strides[1], destination->planes[2], destination->strides[2],
		destination->width, destination->height, kFilterBox) == 0 ? HCV_OK : HCV_ERROR_ARGUMENT;
}
