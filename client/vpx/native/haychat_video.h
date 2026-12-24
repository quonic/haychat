/*
 * haychat_video: a small, fixed C API over libvpx's VP9 encoder and decoder and libyuv's
 * conversion and scaling, for HayChat's video engine (#89, #206). libvpx's configuration
 * structs change between versions and its control calls are variadic, so the client binds this
 * wrapper (client/vpx) rather than libvpx itself, and loads it at runtime like libopus.
 *
 * Pictures are 8-bit I420 (planar Y, then U and V at half width and height, rounded up).
 * Timestamps are on a 90 kHz clock. Nothing here locks: one encoder or decoder is used by one
 * thread at a time; different ones may run on different threads.
 *
 * Copyright (c) 2026 the HayChat authors. Same licence as HayChat (see LICENSE).
 */
#ifndef HAYCHAT_VIDEO_H
#define HAYCHAT_VIDEO_H

#include <stdint.h>

#ifdef _WIN32
#define HCV_EXPORT __declspec(dllexport)
#else
#define HCV_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Bumped on any change to the functions, structs or constants below; the client refuses
 * another. */
#define HCV_ABI_VERSION 2

/* What an encoder is tuned for. */
#define HCV_KIND_CAMERA 0
#define HCV_KIND_SCREEN 1

/* Source pixel formats, named by their byte order in memory. BGRA is DXGI's B8G8R8A8,
 * SDL's ARGB8888 and PipeWire's BGRA on little-endian machines (libyuv calls it ARGB); the
 * X forms ignore the fourth byte. */
#define HCV_FORMAT_I420 0
#define HCV_FORMAT_NV12 1
#define HCV_FORMAT_YUY2 2
#define HCV_FORMAT_BGRA 3
#define HCV_FORMAT_RGBA 4
#define HCV_FORMAT_BGRX 5
#define HCV_FORMAT_RGBX 6

/* HcvEncodedFrame.flags; the same bits as the video fragment header's flags. */
#define HCV_FRAME_KEYFRAME 1u
/* The frame depends only on the base temporal layer: a viewer may move up a layer here. */
#define HCV_FRAME_LAYER_SYNC 2u
/* No later frame references this one. */
#define HCV_FRAME_DISCARDABLE 4u

#define HCV_MAX_TEMPORAL_LAYERS 3

/* The most bytes a frame should have (#351): what the client can send, 1 MiB less the 18 bytes
 * that an encrypted room's seal adds. hcv_encoder_encode encodes a picture again, coarser, when
 * its frame is larger. vpx.MAX_FRAME_BYTES has the same number, and client/vpx's tests compare
 * the two. A library without it is as good to call, so it came without a new ABI version. */
#define HCV_MAX_FRAME_BYTES 1048558
/* How often hcv_encoder_encode encodes one picture for that, at most. */
#define HCV_MAX_ENCODES_PER_FRAME 3

/* Return values; anything below zero is an error. */
#define HCV_OK 0
#define HCV_ERROR_ARGUMENT (-1)
#define HCV_ERROR_CODEC (-2)
#define HCV_ERROR_MEMORY (-3)
#define HCV_ERROR_FORMAT (-4)
/* A frame declares a picture larger than the decoder's limit (hcv_decoder_create). */
#define HCV_ERROR_TOO_LARGE (-5)

typedef struct HcvEncoder HcvEncoder;
typedef struct HcvDecoder HcvDecoder;

typedef struct HcvEncoderConfig {
	/* HCV_KIND_CAMERA or HCV_KIND_SCREEN (VP9's screen content tuning). */
	int32_t kind;
	/* Picture size, 16..8192 (odd sizes are allowed). */
	int32_t width;
	int32_t height;
	/* Frames per second the rate control plans for, 1..120. */
	int32_t fps;
	/* Constant bitrate target, 20..100000 kbps. */
	int32_t targetKbps;
	/* 1..HCV_MAX_TEMPORAL_LAYERS: 3 is L1T3 (base at a quarter of the rate, middle at half,
	 * top at all), 2 is L1T2, 1 has no layering. */
	int32_t temporalLayers;
	/* Encoder threads; 0 is min(cores, 4). */
	int32_t threads;
	/* libvpx's cpu-used, -9..9; 0 takes the kind's default (7 camera, 8 screen). */
	int32_t cpuUsed;
} HcvEncoderConfig;

/* An I420 picture the caller owns (encoder input) or the decoder owns (decoder output). */
typedef struct HcvImage {
	const uint8_t *planes[3];
	int32_t strides[3];
	int32_t width;
	int32_t height;
	int32_t reserved;
} HcvImage;

/* An I420 picture to write into. */
typedef struct HcvI420Buffer {
	uint8_t *planes[3];
	int32_t strides[3];
	int32_t width;
	int32_t height;
	int32_t reserved;
} HcvI420Buffer;

/* A source picture in any HCV_FORMAT_*: planes[0] only for packed formats, Y and UV for NV12,
 * Y, U and V for I420. */
typedef struct HcvSourceImage {
	int32_t format;
	int32_t width;
	int32_t height;
	int32_t reserved;
	const uint8_t *planes[3];
	int32_t strides[3];
	int32_t reserved2;
} HcvSourceImage;

/* One encoded frame, borrowed for the duration of the callback. */
typedef struct HcvEncodedFrame {
	const uint8_t *data;
	int32_t size;
	/* HCV_FRAME_* bits. */
	uint32_t flags;
	/* 0 for the base layer. */
	int32_t temporalID;
	/* How often the picture was encoded: more than once when its frame was larger than
	 * HCV_MAX_FRAME_BYTES. 0 from a library that never does that. */
	int32_t encodes;
	/* The pts passed to hcv_encoder_encode. */
	int64_t pts;
} HcvEncodedFrame;

typedef void (*HcvEncodedFrameCallback)(void *userdata, const HcvEncodedFrame *frame);

HCV_EXPORT int32_t hcv_abi_version(void);
/* libvpx's version string, such as "v1.17.0". */
HCV_EXPORT const char *hcv_vpx_version(void);
/* LIBYUV_VERSION of the headers the wrapper was built with, such as 1922. */
HCV_EXPORT int32_t hcv_yuv_version(void);

/* NULL on failure, with the reason in error (always NUL-terminated when errorSize > 0). */
HCV_EXPORT HcvEncoder *hcv_encoder_create(const HcvEncoderConfig *config, char *error,
	int32_t errorSize);
/* Applies a new configuration. A change of kind, size, layers, threads or cpu-used starts the
 * encoder again (the next frame is a keyframe); fps and bitrate change in place. */
HCV_EXPORT int32_t hcv_encoder_reconfigure(HcvEncoder *encoder, const HcvEncoderConfig *config);
/* Changes the target bitrate from the next frame on. */
HCV_EXPORT int32_t hcv_encoder_set_bitrate(HcvEncoder *encoder, int32_t targetKbps);
/* Encodes one picture of the configured size. Calls callback for each frame the encoder puts
 * out (at most one per call) and returns how many, or an error. pts must increase.
 *
 * A frame larger than HCV_MAX_FRAME_BYTES is encoded again as a coarser keyframe, up to
 * HCV_MAX_ENCODES_PER_FRAME encodes in all, and the frames after it get finer step by step, over
 * two seconds or more. When the last one is still too large it is put out as it is.
 *
 * A camera whose frames take more than the target, because of its noise, gets coarser ones until
 * they fit (#393). For that pts has to follow the real time.
 *
 * The picture is only read: what is changed for libvpx's sake is changed in a copy. */
HCV_EXPORT int32_t hcv_encoder_encode(HcvEncoder *encoder, const HcvImage *image, int64_t pts,
	int32_t forceKeyframe, HcvEncodedFrameCallback callback, void *userdata);
/* For tests: the encoder's own copy of the frame it put out last, which is what later frames are
 * predicted from. A decoder must show the same, pixel for pixel, or everything after it goes wrong
 * for the viewers. Not for a frame with HCV_FRAME_DISCARDABLE: nothing refers to it, so libvpx
 * leaves its copy unfinished. HCV_ERROR_ARGUMENT before the first frame. Valid until the next call
 * on this encoder. The client does not load this one. */
HCV_EXPORT int32_t hcv_encoder_last_picture(HcvEncoder *encoder, HcvImage *out);
/* For tests: in how many blocks of 64x64 pixels the last picture went to libvpx with one pixel
 * changed by one level, so that it looks for motion there (showStaleBlocks in haychat_video.c). */
HCV_EXPORT int32_t hcv_encoder_blocks_changed(const HcvEncoder *encoder);
/* For tests: the quantizer of the last frame, 0 (the finest) to 63, or an error. */
HCV_EXPORT int32_t hcv_encoder_last_quantizer(HcvEncoder *encoder);
/* The last error's text; valid until the next call on this encoder. */
HCV_EXPORT const char *hcv_encoder_error(const HcvEncoder *encoder);
HCV_EXPORT void hcv_encoder_destroy(HcvEncoder *encoder);

/* threads: 0 is min(cores, 4). maxWidth and maxHeight (16..8192 each) are the largest
 * picture the decoder accepts: frames come from other peers, and VP9 lets a frame declare any
 * size up to 65536x65536, which libvpx would allocate for before anyone saw it. NULL on
 * failure, with the reason in error. */
HCV_EXPORT HcvDecoder *hcv_decoder_create(int32_t threads, int32_t maxWidth, int32_t maxHeight,
	char *error, int32_t errorSize);
/* Decodes one whole frame (or a VP9 superframe). Before libvpx sees it, the uncompressed header
 * of every frame in it is read: one that declares a picture wider or taller than the limit is
 * refused with HCV_ERROR_TOO_LARGE, one that cannot be read (truncated, a bad marker or sync
 * code, a reserved bit) with HCV_ERROR_CODEC, and a profile other than 0 (8-bit 4:2:0) with
 * HCV_ERROR_FORMAT; libvpx's frame buffers are also refused above the limit's size. Returns 1
 * with the picture in out (valid until the next decode or destroy), 0 when the frame shows no
 * picture, or an error. corrupted (may be NULL) is set when the decoder reports the picture as
 * corrupt (a missing reference). */
HCV_EXPORT int32_t hcv_decoder_decode(HcvDecoder *decoder, const uint8_t *data, int32_t size,
	HcvImage *out, int32_t *corrupted);
HCV_EXPORT const char *hcv_decoder_error(const HcvDecoder *decoder);
HCV_EXPORT void hcv_decoder_destroy(HcvDecoder *decoder);

/* Bytes of scratch hcv_convert_to_i420 needs for a source of this size that it must scale. */
HCV_EXPORT int64_t hcv_convert_scratch_size(int32_t sourceWidth, int32_t sourceHeight);
/* Converts source to I420 at destination's size, scaling with libyuv's box filter when the
 * sizes differ (through scratch, at least hcv_convert_scratch_size bytes, unless the source is
 * I420 already). No allocation. */
HCV_EXPORT int32_t hcv_convert_to_i420(const HcvSourceImage *source,
	const HcvI420Buffer *destination, uint8_t *scratch, int64_t scratchSize);

#ifdef __cplusplus
}
#endif

#endif
