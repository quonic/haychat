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
 * The rate control plans averages, not single frames: a screen full of text at 3840x2160 is a
 * first keyframe of 1.4 to 3.8 MB, whatever the bitrate, and VP8E_SET_MAX_INTRA_BITRATE_PCT
 * does not change that. So hcv_encoder_encode looks at each frame's size and encodes a picture
 * again when it has to (#351, encodeAgain below).
 *
 * A camera's noise can take several times its bitrate even at the coarsest quantizer of an ordinary
 * frame. Then its frames may be coarser still (#393, ordinaryCoarsest below).
 *
 * When something on a screen stops moving, libvpx has to be shown that its reference is older than
 * the picture before (#377, showStaleBlocks below).
 *
 * Copyright (c) 2026 the HayChat authors. Same licence as HayChat (see LICENSE).
 */
#include "haychat_video.h"

#include <stddef.h>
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

/* The coarsest quantizer of an ordinary frame (more for a camera that is behind its bitrate,
 * ordinaryCoarsest), and two more for a picture whose frame was too large: COARSE makes about half
 * as many bytes as the ordinary one, and VP9 has nothing above COARSEST. */
#define HCV_QUANTIZER_MAX 52
#define HCV_QUANTIZER_COARSE 60
#define HCV_QUANTIZER_COARSEST 63

/* After a frame that was too large (sharpen): how long no frame may be finer than the one that
 * fitted, and by how many quantizers a second they may get finer after that. */
#define HCV_COARSE_HOLD (HCV_TIMEBASE / 2)
#define HCV_SHARPEN_PER_SECOND 30
/* By how many quantizers a frame may be finer than the last one of the base layer: at first (0.7
 * MB for noise in 3840x2160, the hardest picture), and then so that it takes about STEP_BYTES,
 * but never more than MAX_STEP: faint detail costs nothing for a while, and then a lot. */
#define HCV_SHARPEN_FIRST_STEP 3
#define HCV_SHARPEN_MAX_STEP 6
#define HCV_SHARPEN_STEP_BYTES (HCV_MAX_FRAME_BYTES * 6 / 10)

/* A camera that is behind its bitrate (ordinaryCoarsest): how far behind it may be before its
 * frames may be coarser, by how many quantizers for each second more, and how far behind counts at
 * all. COARSEST is reached at 1.6 seconds. Counting much more would keep the picture coarse long
 * after the noise is over. */
#define HCV_DEBT_ALLOWED (HCV_TIMEBASE / 2)
#define HCV_DEBT_QUANTIZERS_PER_SECOND 10
#define HCV_DEBT_MAX (HCV_TIMEBASE * 2)

/* libvpx compares a picture with the one before in blocks of this size (showStaleBlocks). */
#define HCV_BLOCK_SIZE 64

/* A block of the luma: a hash of it in this picture, in the one before, and in the one that the
 * base layer's last frame shows. */
typedef struct HcvBlock {
	uint64_t now;
	uint64_t last;
	uint64_t base;
} HcvBlock;

struct HcvEncoder {
	vpx_codec_ctx_t codec;
	vpx_codec_enc_cfg_t cfg;
	HcvEncoderConfig config;
	int initialised;
	/* Frames since the last keyframe; picks the position in the layer period. */
	uint64_t framesSinceKeyframe;
	int forceNextKeyframe;
	/* The quantizer that made the last frame that was too large small enough, and that
	 * frame's time; 0 once the encoder is back at its ordinary quantizers (sharpen). Until
	 * then: the quantizer of the last frame of the base layer, and by how many quantizers
	 * the next frame may be finer. */
	int coarseQuantizer;
	int64_t coarseSincePTS;
	int baseQuantizer;
	int sharpenStep;
	/* By how much the frames so far were larger than the target allows, in bytes times
	 * HCV_TIMEBASE, and the time up to which the target has paid for them (payDebt). */
	int64_t debt;
	int64_t debtPTS;
	/* For showStaleBlocks: the blocks, row by row (NULL when it has nothing to do), how many of
	 * them libvpx got changed this time, and the luma they are changed in. */
	HcvBlock *blocks;
	int blocksChanged;
	uint8_t *changedLuma;
	char error[HCV_ERROR_SIZE];
};

/* libvpx's decoder holds at most 12 frame buffers (FRAME_BUFFERS: 8 references, the frame
 * being decoded and 3 more); a few spare. */
#define HCV_DECODER_FRAME_BUFFERS 16
/* The frame buffer bound uses the largest border libvpx uses (the encoder's 160; the decoder's
 * is 32 in 1.15 and 1.17), so a later libvpx with a wider border still decodes. */
#define HCV_DECODER_BORDER_ALLOWANCE 160
/* The superframe index hcv_decoder_decode appends to a single frame: 4-byte size, one frame. */
#define HCV_SUPERFRAME_MARKER_ONE_FRAME 0xd8u
#define HCV_SUPERFRAME_ONE_FRAME_INDEX_SIZE 6

typedef struct HcvFrameBuffer {
	uint8_t *data;
	size_t size;
	int inUse;
} HcvFrameBuffer;

struct HcvDecoder {
	vpx_codec_ctx_t codec;
	int initialised;
	int32_t maxWidth;
	int32_t maxHeight;
	/* The largest frame buffer the limit implies; libvpx asks for no more for a picture
	 * within it. */
	size_t maxFrameBufferSize;
	HcvFrameBuffer frameBuffers[HCV_DECODER_FRAME_BUFFERS];
	/* A single frame copied with a one-frame superframe index after it (see
	 * hcv_decoder_decode); grows, never shrinks. */
	uint8_t *wrapped;
	size_t wrappedCapacity;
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

static int finestQuantizer(const HcvEncoderConfig *config) {
	return config->kind == HCV_KIND_SCREEN ? 4 : 2;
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
	cfg->rc_min_quantizer = (unsigned int)finestQuantizer(config);
	cfg->rc_max_quantizer = HCV_QUANTIZER_MAX;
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

/* How many blocks a picture has in this direction, the last one maybe a smaller one. */
static int blocksAcross(int size) {
	return (size + HCV_BLOCK_SIZE - 1) / HCV_BLOCK_SIZE;
}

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
	encoder->coarseQuantizer = 0;
	encoder->debt = 0;
	encoder->debtPTS = 0;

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
	if (screen && config->temporalLayers > 1) {
		/* Without the memory the pictures go to libvpx as they are. */
		encoder->blocks = (HcvBlock *)calloc((size_t)blocksAcross(config->width) *
			(size_t)blocksAcross(config->height), sizeof(HcvBlock));
	}
	return 1;
}

static void closeEncoder(HcvEncoder *encoder) {
	if (encoder->initialised) {
		vpx_codec_destroy(&encoder->codec);
		encoder->initialised = 0;
	}
	free(encoder->blocks);
	encoder->blocks = NULL;
	encoder->blocksChanged = 0;
	free(encoder->changedLuma);
	encoder->changedLuma = NULL;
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

/* Encodes the picture once: as a keyframe, or as the frame at this position of the layer
 * period. frame is what came out; its data is valid until the next encode, its size 0 when
 * nothing came out (with no lag and no dropped frames, there is always one). */
static int32_t encodeOnce(HcvEncoder *encoder, const vpx_image_t *raw, int64_t pts, int keyframe,
	HcvEncodedFrame *frame) {
	if (keyframe) {
		encoder->framesSinceKeyframe = 0;
	}
	int layers = encoder->config.temporalLayers;
	int temporalID;
	vpx_enc_frame_flags_t flags;
	uint32_t frameFlags;
	layerForFrame(layers, encoder->framesSinceKeyframe, &temporalID, &flags, &frameFlags);
	if (keyframe) {
		/* A keyframe updates every reference anyway. But with layers libvpx goes by the update
		 * flags when it decides whether others will refer to a frame, and without any here
		 * those of the frame before would still count. After one that updates nothing, it
		 * leaves the loop filter out of its own copy of the keyframe, and from then on
		 * predicts from pictures that no decoder has (#384). Either of the two flags is enough
		 * for that; both together say what a keyframe does. */
		flags = VPX_EFLAG_FORCE_KF | VP8_EFLAG_FORCE_GF | VP8_EFLAG_FORCE_ARF;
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
	if (vpx_codec_encode(&encoder->codec, raw, (vpx_codec_pts_t)pts, duration, flags,
		VPX_DL_REALTIME) != VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_encode");
		return HCV_ERROR_CODEC;
	}
	encoder->forceNextKeyframe = 0;
	encoder->framesSinceKeyframe++;

	memset(frame, 0, sizeof(*frame));
	vpx_codec_iter_t iterator = NULL;
	const vpx_codec_cx_pkt_t *packet;
	while ((packet = vpx_codec_get_cx_data(&encoder->codec, &iterator)) != NULL) {
		if (packet->kind != VPX_CODEC_CX_FRAME_PKT) {
			continue;
		}
		frame->data = (const uint8_t *)packet->data.frame.buf;
		frame->size = (int32_t)packet->data.frame.sz;
		frame->pts = (int64_t)packet->data.frame.pts;
		frame->temporalID = temporalID;
		frame->flags = frameFlags;
		if (packet->data.frame.flags & VPX_FRAME_IS_KEY) {
			frame->flags = HCV_FRAME_KEYFRAME | HCV_FRAME_LAYER_SYNC;
			frame->temporalID = 0;
		}
	}
	return HCV_OK;
}

/* Not against anybody: it only has to tell two pictures of one screen apart. */
static uint64_t hashBlock(const uint8_t *pixels, int stride, int width, int height) {
	uint64_t a = 0x9e3779b97f4a7c15ull;
	uint64_t b = 0xc2b2ae3d27d4eb4full;
	for (int y = 0; y < height; y++, pixels += stride) {
		int x = 0;
		for (; x + 16 <= width; x += 16) {
			uint64_t words[2];
			memcpy(words, pixels + x, sizeof(words));
			a = (a ^ words[0]) * 0x9e3779b97f4a7c15ull;
			a ^= a >> 29;
			b = (b ^ words[1]) * 0xc2b2ae3d27d4eb4full;
			b ^= b >> 31;
		}
		for (; x < width; x++) {
			a = (a ^ pixels[x]) * 0x9e3779b97f4a7c15ull;
			a ^= a >> 29;
		}
	}
	return a ^ (b * 3);
}

/* Makes libvpx see where a screen's picture differs from the frame's reference (#377).
 *
 * For screens libvpx looks for motion only when a picture differs from the one before it. With
 * layers that is wrong once after every change: when a page stops scrolling, its picture is the
 * same as the one before, but LAST is up to four pictures old and shows the page somewhere else.
 * Without the motion the whole page is encoded from nothing. At 3840x2160 that is a frame that is
 * too large, and then, as a keyframe at a coarse quantizer, a page that is a blur for seconds, each
 * time that scrolling stops.
 *
 * So a block that is the same as in the last picture but not as in LAST gets one of its pixels
 * changed by one level: nobody sees that, but libvpx's comparison does. It is over with the next
 * frame of the base layer, so while a screen stands still, nothing is changed and nothing copied.
 *
 * Only frames at an even place in the layer period need it. The others also refer to the picture
 * right before them (LAST at place 1, GOLDEN at place 3), and there libvpx is right. So of two
 * pictures in a row only one is changed, and they always differ.
 *
 * The change is made in a copy of the luma: the picture is the caller's, who may be showing it. */
static void showStaleBlocks(HcvEncoder *encoder, vpx_image_t *raw, int keyframe) {
	int width = encoder->config.width;
	int height = encoder->config.height;
	const uint8_t *luma = raw->planes[0];
	int stride = raw->stride[0];
	int staleReference = !keyframe && encoder->framesSinceKeyframe % 2 == 0;
	encoder->blocksChanged = 0;
	HcvBlock *block = encoder->blocks;
	for (int y = 0; y < height; y += HCV_BLOCK_SIZE) {
		int rows = height - y < HCV_BLOCK_SIZE ? height - y : HCV_BLOCK_SIZE;
		for (int x = 0; x < width; x += HCV_BLOCK_SIZE, block++) {
			int columns = width - x < HCV_BLOCK_SIZE ? width - x : HCV_BLOCK_SIZE;
			block->now = hashBlock(luma + (ptrdiff_t)y * stride + x, stride, columns, rows);
			int change = staleReference && block->now == block->last &&
				block->now != block->base;
			block->last = block->now;
			if (!change) {
				continue;
			}
			if (encoder->changedLuma == NULL) {
				encoder->changedLuma = (uint8_t *)malloc((size_t)width * (size_t)height);
				if (encoder->changedLuma == NULL) {
					continue;
				}
			}
			if (encoder->blocksChanged == 0) {
				CopyPlane(luma, stride, encoder->changedLuma, width, width, height);
				raw->planes[0] = encoder->changedLuma;
				raw->stride[0] = width;
			}
			encoder->changedLuma[(ptrdiff_t)y * width + x] ^= 1;
			encoder->blocksChanged++;
		}
	}
}

/* Notes what the base layer's last frame shows, which is what the frames after it refer to. */
static void noteBaseBlocks(HcvEncoder *encoder) {
	int count = blocksAcross(encoder->config.width) * blocksAcross(encoder->config.height);
	for (int index = 0; index < count; index++) {
		encoder->blocks[index].base = encoder->blocks[index].now;
	}
}

/* The finest and coarsest quantizer from the next frame on. libvpx gives them to every temporal
 * layer; in the bypass mode used here it does not look at VP9E_SET_SVC_PARAMETERS' own again. */
static int32_t setQuantizers(HcvEncoder *encoder, int finest, int coarsest) {
	encoder->cfg.rc_min_quantizer = (unsigned int)finest;
	encoder->cfg.rc_max_quantizer = (unsigned int)coarsest;
	if (vpx_codec_enc_config_set(&encoder->codec, &encoder->cfg) != VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_enc_config_set");
		return HCV_ERROR_CODEC;
	}
	return HCV_OK;
}

/* What the target pays for in this time, in the unit of debt. */
static int64_t paidIn(const HcvEncoder *encoder, int64_t time) {
	return (int64_t)encoder->config.targetKbps * 125 * time;
}

/* The target pays for the time since the last picture. The bound comes last: at a low target a
 * single frame may be worth more than HCV_DEBT_MAX, and then the pictures are as far apart, since
 * the sender is still sending. Bounded before, the debt would be paid each time, and it would stay
 * like that. */
static void payDebt(HcvEncoder *encoder, int64_t pts) {
	int64_t elapsed = pts - encoder->debtPTS;
	encoder->debtPTS = pts;
	/* All is paid by then, whatever the last frame was; more could overflow. */
	if (elapsed > HCV_TIMEBASE * 1000ll) {
		encoder->debt = 0;
	} else if (elapsed > 0) {
		encoder->debt -= paidIn(encoder, elapsed);
	}
	if (encoder->debt < 0) {
		encoder->debt = 0;
	} else if (encoder->debt > paidIn(encoder, HCV_DEBT_MAX)) {
		encoder->debt = paidIn(encoder, HCV_DEBT_MAX);
	}
}

/* The coarsest quantizer of an ordinary frame.
 *
 * The noise of a camera in poor light is new in every picture, and at HCV_QUANTIZER_MAX it can
 * still take several times a low target (3.5 times for 1280x720 at 150 kbit/s). The sender then
 * holds most pictures back. So a camera that falls behind its target gets coarser frames, one
 * quantizer for each tenth of a second, until they fit: the debt then stays where it is.
 *
 * A higher limit for every camera would cost those without noise up to 1.6 dB. libvpx goes by the
 * limit as soon as its buffer is a little below what it aims at, not only when nothing else helps.
 * Such a camera is never this far behind, and is encoded as if this was not there.
 *
 * Not for screens: text at COARSEST cannot be read, and fewer pictures of it are better. */
static int ordinaryCoarsest(const HcvEncoder *encoder) {
	int64_t debt = encoder->debt - paidIn(encoder, HCV_DEBT_ALLOWED);
	if (encoder->config.kind != HCV_KIND_CAMERA || debt <= 0) {
		return HCV_QUANTIZER_MAX;
	}
	int64_t coarser = debt * HCV_DEBT_QUANTIZERS_PER_SECOND / paidIn(encoder, HCV_TIMEBASE);
	return coarser < HCV_QUANTIZER_COARSEST - HCV_QUANTIZER_MAX ?
		HCV_QUANTIZER_MAX + (int)coarser : HCV_QUANTIZER_COARSEST;
}

/* The quantizer to encode a picture with again whose frame had size bytes at quantizer. The
 * ordinary coarsest one is worth a try only when it will probably do: it makes a frame smaller by
 * about 7% of its new size for each step from a finer one (text and noise, measured; 6% here).
 * Always coarser than what was too large, also when that was a camera's frame above
 * HCV_QUANTIZER_MAX; at COARSEST there is nothing left to try (encodeAgain). */
static int coarserQuantizer(int32_t size, int quantizer) {
	if (quantizer < HCV_QUANTIZER_MAX && (int64_t)size * 100 <=
		(int64_t)HCV_MAX_FRAME_BYTES * (100 + 6 * (HCV_QUANTIZER_MAX - quantizer))) {
		return HCV_QUANTIZER_MAX;
	}
	return quantizer < HCV_QUANTIZER_COARSE ? HCV_QUANTIZER_COARSE : HCV_QUANTIZER_COARSEST;
}

/* Encodes the picture again, coarser, until its frame is small enough. As a keyframe: the frame
 * that was too large is never sent, but the encoder has already taken it as a reference. */
static int32_t encodeAgain(HcvEncoder *encoder, const vpx_image_t *raw, int64_t pts,
	HcvEncodedFrame *frame) {
	int32_t encodes = 1;
	int quantizer = 0;
	if (vpx_codec_control(&encoder->codec, VP8E_GET_LAST_QUANTIZER_64, &quantizer) !=
		VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_control(VP8E_GET_LAST_QUANTIZER_64)");
		return HCV_ERROR_CODEC;
	}
	while (frame->size > HCV_MAX_FRAME_BYTES && quantizer < HCV_QUANTIZER_COARSEST &&
		encodes < HCV_MAX_ENCODES_PER_FRAME) {
		quantizer = coarserQuantizer(frame->size, quantizer);
		/* What was too fine for a whole picture a moment ago most likely still is. */
		if (quantizer < encoder->coarseQuantizer) {
			quantizer = encoder->coarseQuantizer;
		}
		/* Noted before anything can fail, so that sharpen takes these quantizers back. */
		encoder->coarseQuantizer = quantizer;
		encoder->coarseSincePTS = pts;
		encoder->baseQuantizer = quantizer;
		encoder->sharpenStep = HCV_SHARPEN_FIRST_STEP;
		int32_t result = setQuantizers(encoder, quantizer, quantizer);
		if (result == HCV_OK) {
			result = encodeOnce(encoder, raw, pts, 1, frame);
		}
		if (result != HCV_OK) {
			return result;
		}
		encodes++;
	}
	frame->encodes = encodes;
	return HCV_OK;
}

/* Sets the quantizers for the picture at pts after a frame that was too large. The rate control
 * has room for a while after a coarse frame and would spend it at once, on a frame that is too
 * large again; so the frames get finer step by step instead. Two rules, the coarser one counts:
 *
 * - By time: nothing finer than what fitted for HCV_COARSE_HOLD, then HCV_SHARPEN_PER_SECOND.
 *   Until that has reached the finest quantizer (two and a half seconds), frames may also be
 *   coarser than usual, so that a screen that changes all the time is not encoded again for
 *   every frame: with new noise in each picture at 3840x2160 it is one in a second or fewer.
 * - By picture: at most sharpenStep finer than the last frame of the base layer, which is what
 *   the next one of that layer refers to. An unchanged Windows desktop is a frame every 500 ms:
 *   by time alone one frame would carry all the detail, and be too large each time.
 *
 * Whatever the pictures, it is at most three encodes more in each HCV_COARSE_HOLD, one for each of
 * the quantizers above.
 *
 * At a low bitrate the base layer may never reach the finest quantizer, and this goes on for good.
 * That is 32 us a frame, and better than an end once the bitrate alone holds the quantizer back: a
 * page that was scrolled at 8 Mbit/s and then is a frame every 500 ms gives the rate control room
 * at once, and without the second rule the next frame was too large again. */
static int32_t sharpen(HcvEncoder *encoder, int64_t pts) {
	int finest = finestQuantizer(&encoder->config);
	int coarsest = ordinaryCoarsest(encoder);
	int quantizer = encoder->baseQuantizer - encoder->sharpenStep;
	int64_t elapsed = pts - encoder->coarseSincePTS - HCV_COARSE_HOLD;
	int64_t byTime = encoder->coarseQuantizer;
	if (elapsed > 0) {
		byTime -= elapsed * HCV_SHARPEN_PER_SECOND / HCV_TIMEBASE;
	}
	if (byTime > finest) {
		coarsest = HCV_QUANTIZER_COARSEST;
	}
	if (quantizer < byTime) {
		quantizer = (int)byTime;
	}
	if (quantizer < finest) {
		quantizer = finest;
	}
	int32_t result = setQuantizers(encoder, quantizer,
		quantizer > coarsest ? quantizer : coarsest);
	if (result == HCV_OK && quantizer == finest) {
		encoder->coarseQuantizer = 0;
	}
	return result;
}

/* Works out sharpenStep from what this frame of the base layer cost: a quantizer finer is 0.09 MB
 * for a page of text at 3840x2160, 0.23 MB for noise, and hardly anything for an even surface. */
static void learnStep(HcvEncoder *encoder, const HcvEncodedFrame *frame) {
	int quantizer = 0;
	if (vpx_codec_control(&encoder->codec, VP8E_GET_LAST_QUANTIZER_64, &quantizer) !=
		VPX_CODEC_OK) {
		return;
	}
	int finer = encoder->baseQuantizer - quantizer;
	if (finer > 0 && !(frame->flags & HCV_FRAME_KEYFRAME)) {
		int64_t step = (int64_t)HCV_SHARPEN_STEP_BYTES * finer / frame->size;
		encoder->sharpenStep = step < 1 ? 1 :
			step > HCV_SHARPEN_MAX_STEP ? HCV_SHARPEN_MAX_STEP : (int)step;
	}
	encoder->baseQuantizer = quantizer;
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

	payDebt(encoder, pts);
	int coarsest = ordinaryCoarsest(encoder);
	int32_t result = HCV_OK;
	if (encoder->coarseQuantizer != 0) {
		result = sharpen(encoder, pts);
	} else if (encoder->cfg.rc_max_quantizer != (unsigned int)coarsest) {
		result = setQuantizers(encoder, finestQuantizer(&encoder->config), coarsest);
	}
	if (result != HCV_OK) {
		return result;
	}
	int keyframe = forceKeyframe || encoder->forceNextKeyframe;
	if (encoder->blocks != NULL) {
		showStaleBlocks(encoder, &raw, keyframe);
	}
	HcvEncodedFrame frame;
	result = encodeOnce(encoder, &raw, pts, keyframe, &frame);
	if (result != HCV_OK) {
		return result;
	}
	if (frame.size == 0) {
		return 0;
	}
	frame.encodes = 1;
	if (frame.size > HCV_MAX_FRAME_BYTES) {
		result = encodeAgain(encoder, &raw, pts, &frame);
		if (result != HCV_OK) {
			/* The next frame must not refer to the one that is not put out. */
			encoder->forceNextKeyframe = 1;
			return result;
		}
	}
	encoder->debt += (int64_t)frame.size * HCV_TIMEBASE;
	if (encoder->coarseQuantizer != 0 && frame.temporalID == 0) {
		learnStep(encoder, &frame);
	}
	if (encoder->blocks != NULL && frame.temporalID == 0) {
		noteBaseBlocks(encoder);
	}
	callback(userdata, &frame);
	return 1;
}

HCV_EXPORT int32_t hcv_encoder_last_picture(HcvEncoder *encoder, HcvImage *out) {
	if (encoder == NULL || out == NULL || !encoder->initialised) {
		return HCV_ERROR_ARGUMENT;
	}
	vp9_ref_frame_t last;
	memset(&last, 0, sizeof(last));
	if (vpx_codec_control(&encoder->codec, VP9_GET_REFERENCE, &last) != VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_control(VP9_GET_REFERENCE)");
		return HCV_ERROR_CODEC;
	}
	if (last.img.planes[0] == NULL || last.img.d_w == 0 || last.img.d_h == 0) {
		/* libvpx calls that a success. */
		snprintf(encoder->error, sizeof(encoder->error), "no picture was encoded yet");
		return HCV_ERROR_ARGUMENT;
	}
	memset(out, 0, sizeof(*out));
	for (int plane = 0; plane < 3; plane++) {
		out->planes[plane] = last.img.planes[plane];
		out->strides[plane] = last.img.stride[plane];
	}
	out->width = (int32_t)last.img.d_w;
	out->height = (int32_t)last.img.d_h;
	return HCV_OK;
}

HCV_EXPORT int32_t hcv_encoder_blocks_changed(const HcvEncoder *encoder) {
	return encoder != NULL ? encoder->blocksChanged : 0;
}

HCV_EXPORT int32_t hcv_encoder_last_quantizer(HcvEncoder *encoder) {
	int quantizer = 0;
	if (encoder == NULL || !encoder->initialised) {
		return HCV_ERROR_ARGUMENT;
	}
	if (vpx_codec_control(&encoder->codec, VP8E_GET_LAST_QUANTIZER_64, &quantizer) !=
		VPX_CODEC_OK) {
		setCodecError(encoder, "vpx_codec_control(VP8E_GET_LAST_QUANTIZER_64)");
		return HCV_ERROR_CODEC;
	}
	return quantizer;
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

/* ── Decoder size limit ─────────────────────────────────────────────
 *
 * Frames come from other peers, and a VP9 frame may declare any size up to 65536x65536; libvpx
 * allocates its context and frame buffers for that size while it reads the header, before the
 * caller could look. So every frame's uncompressed header (VP9 bitstream specification 6.2) is
 * read here first, and libvpx only sees data whose every frame is within the limit:
 *
 * - keyframes and intra-only frames carry their size: checked against the limit;
 * - inter frames carry it in frame_size_with_refs: a found_ref bit per reference, and an
 *   explicit size (checked) only when none is set. A reference's size is trusted, because every
 *   picture in a reference slot was decoded from a frame that passed this check;
 * - show_existing_frame shows a reference: nothing to check;
 * - a superframe (an index at the end, listing up to 8 frames) is checked frame by frame, at
 *   the offsets and sizes libvpx will decode;
 * - without an index libvpx decodes frame after frame until the data ends, and where one frame
 *   ends is known only after decoding it. So a single frame is copied and given a one-frame
 *   superframe index, which makes libvpx decode exactly the frame that was checked.
 *
 * The frame buffer callbacks are a second guard: they refuse a buffer larger than a picture at
 * the limit needs. */

typedef struct HcvBitReader {
	const uint8_t *data;
	size_t size;
	size_t bit;
	int overrun;
} HcvBitReader;

static uint32_t readBits(HcvBitReader *reader, int count) {
	uint32_t value = 0;
	for (int i = 0; i < count; i++) {
		if (reader->bit >= reader->size * 8) {
			reader->overrun = 1;
			return 0;
		}
		uint32_t bit = (reader->data[reader->bit >> 3] >> (7 - (reader->bit & 7))) & 1u;
		value = (value << 1) | bit;
		reader->bit++;
	}
	return value;
}

#define HCV_VP9_FRAME_MARKER 2u
#define HCV_VP9_SYNC_CODE 0x498342u
#define HCV_VP9_CS_RGB 7u

/* color_config(): only reads past it; libvpx refuses the combinations it does not support. */
static int readColorConfig(HcvBitReader *reader, uint32_t profile) {
	if (profile >= 2) {
		(void)readBits(reader, 1); /* ten_or_twelve_bit */
	}
	uint32_t colorSpace = readBits(reader, 3);
	if (colorSpace != HCV_VP9_CS_RGB) {
		(void)readBits(reader, 1); /* color_range */
		if (profile == 1 || profile == 3) {
			(void)readBits(reader, 2); /* subsampling_x, subsampling_y */
			if (readBits(reader, 1) != 0) {
				return 0;
			}
		}
	} else if (profile == 1 || profile == 3) {
		if (readBits(reader, 1) != 0) {
			return 0;
		}
	}
	return 1;
}

static int sizeError(HcvDecoder *decoder, uint32_t width, uint32_t height) {
	snprintf(decoder->error, sizeof(decoder->error),
		"the frame is %ux%u, larger than the decoder's limit of %dx%d", width, height,
		decoder->maxWidth, decoder->maxHeight);
	return HCV_ERROR_TOO_LARGE;
}

static int headerError(HcvDecoder *decoder, const char *what) {
	snprintf(decoder->error, sizeof(decoder->error), "unreadable VP9 frame header: %s", what);
	return HCV_ERROR_CODEC;
}

/* Reads one frame's uncompressed header up to its size and checks the size. */
static int checkFrameHeader(HcvDecoder *decoder, const uint8_t *data, size_t size) {
	HcvBitReader reader = {data, size, 0, 0};
	if (size == 0) {
		return headerError(decoder, "empty frame");
	}
	if (readBits(&reader, 2) != HCV_VP9_FRAME_MARKER) {
		return headerError(decoder, "no frame marker");
	}
	uint32_t profile = readBits(&reader, 1);
	profile |= readBits(&reader, 1) << 1;
	if (profile == 3 && readBits(&reader, 1) != 0) {
		return headerError(decoder, "reserved profile");
	}
	uint32_t showExistingFrame = readBits(&reader, 1);
	if (reader.overrun) {
		return headerError(decoder, "truncated");
	}
	if (profile != 0) {
		snprintf(decoder->error, sizeof(decoder->error),
			"VP9 profile %u is not supported (only profile 0, 8-bit 4:2:0)", profile);
		return HCV_ERROR_FORMAT;
	}
	if (showExistingFrame) {
		(void)readBits(&reader, 3); /* frame_to_show_map_idx */
		return reader.overrun ? headerError(decoder, "truncated") : HCV_OK;
	}
	uint32_t frameType = readBits(&reader, 1);
	uint32_t showFrame = readBits(&reader, 1);
	uint32_t errorResilient = readBits(&reader, 1);
	int explicitSize = 0;
	if (frameType == 0) {
		/* A keyframe. */
		if (readBits(&reader, 24) != HCV_VP9_SYNC_CODE) {
			return headerError(decoder, reader.overrun ? "truncated" : "bad sync code");
		}
		if (!readColorConfig(&reader, profile)) {
			return headerError(decoder, "reserved bit set");
		}
		explicitSize = 1;
	} else {
		uint32_t intraOnly = showFrame ? 0 : readBits(&reader, 1);
		if (!errorResilient) {
			(void)readBits(&reader, 2); /* reset_frame_context */
		}
		if (intraOnly) {
			if (readBits(&reader, 24) != HCV_VP9_SYNC_CODE) {
				return headerError(decoder, reader.overrun ? "truncated" : "bad sync code");
			}
			if (profile > 0 && !readColorConfig(&reader, profile)) {
				return headerError(decoder, "reserved bit set");
			}
			(void)readBits(&reader, 8); /* refresh_frame_flags */
			explicitSize = 1;
		} else {
			(void)readBits(&reader, 8); /* refresh_frame_flags */
			for (int i = 0; i < 3; i++) {
				(void)readBits(&reader, 3); /* ref_frame_idx */
				(void)readBits(&reader, 1); /* ref_frame_sign_bias */
			}
			/* frame_size_with_refs(): the size of the first reference whose found_ref is
			 * set, or an explicit size when none is. */
			explicitSize = 1;
			for (int i = 0; i < 3; i++) {
				if (readBits(&reader, 1)) {
					explicitSize = 0;
					break;
				}
			}
		}
	}
	if (explicitSize) {
		uint32_t width = readBits(&reader, 16) + 1;
		uint32_t height = readBits(&reader, 16) + 1;
		if (reader.overrun) {
			return headerError(decoder, "truncated");
		}
		if (width > (uint32_t)decoder->maxWidth || height > (uint32_t)decoder->maxHeight) {
			return sizeError(decoder, width, height);
		}
	}
	return reader.overrun ? headerError(decoder, "truncated") : HCV_OK;
}

/* Checks every frame in data the way libvpx will split it (vp9_parse_superframe_index and
 * decoder_decode). *superframe is set when data carries an index. */
static int checkFrames(HcvDecoder *decoder, const uint8_t *data, size_t size, int *superframe) {
	*superframe = 0;
	uint8_t marker = data[size - 1];
	if ((marker & 0xe0u) != 0xc0u) {
		return checkFrameHeader(decoder, data, size);
	}
	size_t frames = (size_t)(marker & 0x7u) + 1;
	size_t bytesPerSize = (size_t)((marker >> 3) & 0x3u) + 1;
	size_t indexSize = 2 + bytesPerSize * frames;
	if (size < indexSize || data[size - indexSize] != marker) {
		return headerError(decoder, "bad superframe index");
	}
	*superframe = 1;
	const uint8_t *sizes = data + size - indexSize + 1;
	size_t offset = 0;
	for (size_t frame = 0; frame < frames; frame++) {
		size_t frameSize = 0;
		for (size_t byte = 0; byte < bytesPerSize; byte++) {
			frameSize |= (size_t)sizes[frame * bytesPerSize + byte] << (byte * 8);
		}
		/* libvpx bounds each frame by the end of the data (index included). */
		if (frameSize == 0 || frameSize > size - offset) {
			return headerError(decoder, "bad superframe frame size");
		}
		int result = checkFrameHeader(decoder, data + offset, frameSize);
		if (result != HCV_OK) {
			return result;
		}
		offset += frameSize;
	}
	return HCV_OK;
}

/* The bytes libvpx's vpx_realloc_frame_buffer asks for an 8-bit 4:2:0 picture of this size,
 * with a border of HCV_DECODER_BORDER_ALLOWANCE and the address alignment's 31 bytes. */
static size_t frameBufferBound(int32_t width, int32_t height) {
	const uint64_t border = HCV_DECODER_BORDER_ALLOWANCE;
	uint64_t alignedWidth = ((uint64_t)width + 7) & ~(uint64_t)7;
	uint64_t alignedHeight = ((uint64_t)height + 7) & ~(uint64_t)7;
	uint64_t yStride = (alignedWidth + 2 * border + 31) & ~(uint64_t)31;
	uint64_t ySize = (alignedHeight + 2 * border) * yStride + 32;
	uint64_t uvSize = (alignedHeight / 2 + border) * (yStride / 2) + 32;
	return (size_t)(ySize + 2 * uvSize + 31);
}

static int getFrameBuffer(void *priv, size_t minSize, vpx_codec_frame_buffer_t *fb) {
	HcvDecoder *decoder = (HcvDecoder *)priv;
	if (minSize > decoder->maxFrameBufferSize) {
		return -1;
	}
	HcvFrameBuffer *chosen = NULL;
	for (int i = 0; i < HCV_DECODER_FRAME_BUFFERS; i++) {
		HcvFrameBuffer *buffer = &decoder->frameBuffers[i];
		if (buffer->inUse) {
			continue;
		}
		if (buffer->size >= minSize) {
			chosen = buffer;
			break;
		}
		if (chosen == NULL) {
			chosen = buffer;
		}
	}
	if (chosen == NULL) {
		return -1;
	}
	if (chosen->size < minSize) {
		/* libvpx wants new buffers zeroed (vpx_frame_buffer.h), as its own pool does. */
		free(chosen->data);
		chosen->data = (uint8_t *)calloc(1, minSize);
		chosen->size = chosen->data != NULL ? minSize : 0;
		if (chosen->data == NULL) {
			return -1;
		}
	}
	chosen->inUse = 1;
	fb->data = chosen->data;
	fb->size = chosen->size;
	fb->priv = chosen;
	return 0;
}

static int releaseFrameBuffer(void *priv, vpx_codec_frame_buffer_t *fb) {
	(void)priv;
	HcvFrameBuffer *buffer = (HcvFrameBuffer *)fb->priv;
	if (buffer != NULL) {
		buffer->inUse = 0;
	}
	return 0;
}

static void freeDecoder(HcvDecoder *decoder) {
	if (decoder->initialised) {
		vpx_codec_destroy(&decoder->codec);
	}
	for (int i = 0; i < HCV_DECODER_FRAME_BUFFERS; i++) {
		free(decoder->frameBuffers[i].data);
	}
	free(decoder->wrapped);
	free(decoder);
}

HCV_EXPORT HcvDecoder *hcv_decoder_create(int32_t threads, int32_t maxWidth, int32_t maxHeight,
	char *error, int32_t errorSize) {
	copyError(error, errorSize, "");
	if (maxWidth < HCV_MIN_SIZE || maxWidth > HCV_MAX_SIZE || maxHeight < HCV_MIN_SIZE ||
		maxHeight > HCV_MAX_SIZE) {
		copyError(error, errorSize, "invalid decoder size limit");
		return NULL;
	}
	HcvDecoder *decoder = (HcvDecoder *)calloc(1, sizeof(HcvDecoder));
	if (decoder == NULL) {
		copyError(error, errorSize, "out of memory");
		return NULL;
	}
	decoder->maxWidth = maxWidth;
	decoder->maxHeight = maxHeight;
	decoder->maxFrameBufferSize = frameBufferBound(maxWidth, maxHeight);
	vpx_codec_dec_cfg_t cfg;
	memset(&cfg, 0, sizeof(cfg));
	cfg.threads = (unsigned int)threadCount(threads);
	if (vpx_codec_dec_init(&decoder->codec, vpx_codec_vp9_dx(), &cfg, 0) != VPX_CODEC_OK) {
		char text[HCV_ERROR_SIZE];
		snprintf(text, sizeof(text), "vpx_codec_dec_init: %s", vpx_codec_error(&decoder->codec));
		copyError(error, errorSize, text);
		freeDecoder(decoder);
		return NULL;
	}
	decoder->initialised = 1;
	/* Before the first decode: libvpx refuses a change once it has decoded. */
	if (vpx_codec_set_frame_buffer_functions(&decoder->codec, getFrameBuffer,
		releaseFrameBuffer, decoder) != VPX_CODEC_OK) {
		char text[HCV_ERROR_SIZE];
		snprintf(text, sizeof(text), "vpx_codec_set_frame_buffer_functions: %s",
			vpx_codec_error(&decoder->codec));
		copyError(error, errorSize, text);
		freeDecoder(decoder);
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
	int superframe = 0;
	int checked = checkFrames(decoder, data, (size_t)size, &superframe);
	if (checked != HCV_OK) {
		return checked;
	}
	const uint8_t *input = data;
	size_t inputSize = (size_t)size;
	if (!superframe) {
		size_t needed = (size_t)size + HCV_SUPERFRAME_ONE_FRAME_INDEX_SIZE;
		if (needed > decoder->wrappedCapacity) {
			uint8_t *grown = (uint8_t *)realloc(decoder->wrapped, needed);
			if (grown == NULL) {
				snprintf(decoder->error, sizeof(decoder->error), "out of memory");
				return HCV_ERROR_MEMORY;
			}
			decoder->wrapped = grown;
			decoder->wrappedCapacity = needed;
		}
		memcpy(decoder->wrapped, data, (size_t)size);
		uint8_t *index = decoder->wrapped + size;
		index[0] = HCV_SUPERFRAME_MARKER_ONE_FRAME;
		for (int byte = 0; byte < 4; byte++) {
			index[1 + byte] = (uint8_t)(((uint32_t)size >> (byte * 8)) & 0xffu);
		}
		index[5] = HCV_SUPERFRAME_MARKER_ONE_FRAME;
		input = decoder->wrapped;
		inputSize = needed;
	}
	if (vpx_codec_decode(&decoder->codec, input, (unsigned int)inputSize, NULL, 0) !=
		VPX_CODEC_OK) {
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
	/* Cannot happen after the header check; never hand out a picture above the limit. */
	if (image->d_w > (unsigned int)decoder->maxWidth ||
		image->d_h > (unsigned int)decoder->maxHeight) {
		return sizeError(decoder, image->d_w, image->d_h);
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
		freeDecoder(decoder);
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
