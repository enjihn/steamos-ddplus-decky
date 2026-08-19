/*
 * E-AC-3 Output Plugin
 *
 * Copyright (c) 2006 by Takashi Iwai <tiwai@suse.de>
 * Copyright (c) 2026 SteamOS CEC Volume OSD contributors
 *
 * This library is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as
 * published by the Free Software Foundation; either version 2.1 of
 * the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
 */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define __USE_XOPEN
#include <unistd.h>
#include <alsa/asoundlib.h>
#include <alsa/pcm_external.h>
#include <alsa/pcm_plugin.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>

/*
 * This file is derived from alsa-plugins 1.2.12 pcm_a52.c, pinned at
 * 52574cb5ccbb8b546df2759e4b341a20332269b6.  The PCM/ioplug plumbing and
 * channel reorder remain under the original LGPL-2.1-or-later terms.
 *
 * E-AC-3 is deliberately a different ALSA PCM type.  AC-3 and E-AC-3 use
 * incompatible IEC 61937 burst types, length units, burst sizes, and carrier
 * rates.  Never alias this implementation over the stock a52 plugin.
 */

#define EAC3_FRAME_SIZE                 1536U
#define EAC3_CARRIER_SCALE              4U
#define EAC3_CARRIER_RATE               192000U
#define EAC3_BURST_BYTES                24576U
#define EAC3_BURST_HEADER_BYTES         8U
#define IEC61937_EAC3_DATA_TYPE         0x0015U
#define CEA_SAD_EAC3_CODING_TYPE        0x0aU
#define CEA_ELD_HEADER_BYTES             4U
#define CEA_ELD_FIXED_BYTES             20U
#define CEA_ELD_VERSION_OFFSET           0U
#define CEA_ELD_VERSION_SHIFT            3U
#define CEA_ELD_VERSION_MASK             0x1fU
#define CEA_ELD_VERSION_CEA861D          2U
#define CEA_ELD_VERSION_PARTIAL         31U
#define CEA_ELD_BASELINE_LENGTH_OFFSET   2U
#define CEA_ELD_MNL_OFFSET               4U
#define CEA_ELD_MNL_MASK                 0x1fU
#define CEA_ELD_MNL_MAX                 16U
#define CEA_ELD_SAD_COUNT_OFFSET         5U
#define CEA_ELD_SAD_COUNT_SHIFT          4U
#define CEA_ELD_SAD_COUNT_MASK           0x0fU
#define CEA_ELD_SPEAKER_OFFSET           7U
#define CEA_ELD_SPEAKER_MASK             0x7fU
#define CEA_ELD_SPEAKER_REAR_LR          (1U << 3)
#define CEA_ELD_SPEAKER_REAR_CENTER_LR   (1U << 6)
#define CEA_ELD_SPEAKER_71_SURROUNDS     \
	(CEA_ELD_SPEAKER_REAR_LR | CEA_ELD_SPEAKER_REAR_CENTER_LR)
#define EAC3_DEFAULT_BITRATE_KBPS       768U
#define EAC3_DEPENDENT_BITRATE_KBPS     512U
#define EAC3_INDEPENDENT_768_BYTES      3072U
#define EAC3_DEPENDENT_512_BYTES        2048U
#define EAC3_71_PAYLOAD_BYTES           5120U
#define EAC3_71_DEPENDENT_CHANMAP       0x1a00U

#ifndef ESTRPIPE
#define ESTRPIPE ESPIPE
#endif

/* some compatibility wrappers */
#ifndef AV_VERSION_INT
#define AV_VERSION_INT(a, b, c) (((a) << 16) | ((b) << 8) | (c))
#endif
#ifndef LIBAVCODEC_VERSION_INT
#define LIBAVCODEC_VERSION_INT  AV_VERSION_INT(LIBAVCODEC_VERSION_MAJOR, \
                                               LIBAVCODEC_VERSION_MINOR, \
                                               LIBAVCODEC_VERSION_MICRO)
#endif

#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(53, 34, 0)
#include <libavutil/channel_layout.h>
#include <libavutil/mem.h>
#define USE_AVCODEC_FRAME 1
#endif

#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(58, 91, 0)
#include <libavcodec/packet.h>
#define USE_AVCODEC_PACKET_ALLOC
#endif

#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(54, 0, 0)
#ifndef AV_CH_LAYOUT_STEREO
#define AV_CH_LAYOUT_STEREO	CH_LAYOUT_STEREO
#define AV_CH_LAYOUT_QUAD	CH_LAYOUT_QUAD
#define AV_CH_LAYOUT_5POINT1	CH_LAYOUT_5POINT1
#endif
#endif

#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(52, 95, 0)
#ifndef AV_SAMPLE_FMT_S16
#define AV_SAMPLE_FMT_S16	SAMPLE_FMT_S16
#endif
#endif

#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(54, 25, 0)
#define AV_CODEC_ID_AC3 CODEC_ID_AC3
#endif

#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(56, 56, 0)
#ifndef AV_INPUT_BUFFER_PADDING_SIZE
#define AV_INPUT_BUFFER_PADDING_SIZE   FF_INPUT_BUFFER_PADDING_SIZE
#endif
#endif

#if LIBAVCODEC_VERSION_INT < 0x371c01
#define av_frame_alloc avcodec_alloc_frame
#define av_frame_free avcodec_free_frame
#endif

#define HAVE_AVCODEC_FREE_CONTEXT (LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(55, 69, 100))
#define HAVE_CH_LAYOUT (LIBAVUTIL_VERSION_INT >= AV_VERSION_INT(57, 28, 100))

struct eac3_ctx {
	snd_pcm_ioplug_t io;
	snd_pcm_t *slave;
	const AVCodec *codec;
	AVCodecContext *avctx;
	AVCodecContext *dep_avctx;
	snd_pcm_format_t src_format;
	unsigned int src_sample_bits;
	unsigned int src_sample_bytes;
	snd_pcm_format_t format;
	int av_format;
	unsigned int channels;
	unsigned int rate;
	unsigned int bitrate;
	unsigned int dependent_bitrate;
	int card_index;
	unsigned int device;
	void *inbuf;
	void *dep_inbuf;
	unsigned char *outbuf;
	unsigned char *outbuf1;
	unsigned char *outbuf2;
	int outbuf_size;
	int remain;
	int filled;
	unsigned int slave_period_size;
	unsigned int slave_buffer_size;
	snd_pcm_uframes_t pointer;
	snd_pcm_uframes_t boundary;
	snd_pcm_hw_params_t *hw_params;
#ifdef USE_AVCODEC_PACKET_ALLOC
	AVPacket *pkt;
	AVPacket *dep_pkt;
#endif
#ifdef USE_AVCODEC_FRAME
	AVFrame *frame;
	AVFrame *dep_frame;
	int is_planar;
#endif
};

/*
 * Validate the constrained elementary stream emitted by FFmpeg's native
 * E-AC-3 encoder.  This seam accepts one complete six-block, 48 kHz,
 * independent-substream-0 frame.  Paired 7.1 mode validates the dependent
 * syncframe separately before treating their concatenation as a presentation.
 */
int steamos_eac3_validate_frame(const uint8_t *payload, size_t payload_bytes)
{
	unsigned int stream_type;
	unsigned int substream_id;
	unsigned int declared_bytes;
	unsigned int fscod;
	unsigned int numblkscod;
	unsigned int bsid;

	if (!payload || payload_bytes < 6)
		return -EINVAL;
	if (payload_bytes > EAC3_BURST_BYTES - EAC3_BURST_HEADER_BYTES)
		return -EMSGSIZE;
	if (payload_bytes & 1U)
		return -EINVAL;
	if (payload[0] != 0x0b || payload[1] != 0x77)
		return -EINVAL;

	stream_type = payload[2] >> 6;
	substream_id = (payload[2] >> 3) & 0x07;
	declared_bytes = ((((unsigned int)payload[2] & 0x07) << 8) |
			  payload[3]) + 1U;
	declared_bytes *= 2U;
	fscod = payload[4] >> 6;
	numblkscod = (payload[4] >> 4) & 0x03;
	bsid = payload[5] >> 3;

	if (stream_type != 0 || substream_id != 0)
		return -EINVAL;
	if (declared_bytes != payload_bytes)
		return -EINVAL;
	if (fscod != 0 || numblkscod != 3)
		return -EINVAL;
	if (bsid <= 10 || bsid > 16)
		return -EINVAL;

	return 0;
}

struct eac3_bit_reader {
	const uint8_t *data;
	size_t bits;
	size_t pos;
};

static int eac3_read_bits(struct eac3_bit_reader *br, unsigned int count,
			  unsigned int *value)
{
	unsigned int result = 0;
	unsigned int i;

	if (!br || !value || count > 24 || br->pos > br->bits ||
	    count > br->bits - br->pos)
		return -EINVAL;
	for (i = 0; i < count; ++i) {
		result <<= 1;
		result |= (br->data[br->pos / 8] >>
			   (7 - (br->pos % 8))) & 1U;
		br->pos++;
	}
	*value = result;
	return 0;
}

int steamos_eac3_validate_dependent_frame(const uint8_t *payload,
					   size_t payload_bytes,
					   unsigned int expected_chanmap)
{
	struct eac3_bit_reader br = { payload, payload_bytes * 8U, 0 };
	unsigned int value;
	unsigned int declared_bytes;
	unsigned int fscod;
	unsigned int numblkscod;
	unsigned int bsid;

	if (!payload || payload_bytes < 10 ||
	    payload_bytes > EAC3_BURST_BYTES - EAC3_BURST_HEADER_BYTES ||
	    (payload_bytes & 1U) || expected_chanmap > 0xffffU)
		return -EINVAL;
	if (eac3_read_bits(&br, 16, &value) < 0 || value != 0x0b77 ||
	    eac3_read_bits(&br, 2, &value) < 0 || value != 1 ||
	    eac3_read_bits(&br, 3, &value) < 0 || value != 0 ||
	    eac3_read_bits(&br, 11, &value) < 0)
		return -EINVAL;
	declared_bytes = (value + 1U) * 2U;
	if (declared_bytes != payload_bytes)
		return -EINVAL;
	if (eac3_read_bits(&br, 2, &fscod) < 0 || fscod != 0 ||
	    eac3_read_bits(&br, 2, &numblkscod) < 0 || numblkscod != 3 ||
	    eac3_read_bits(&br, 3, &value) < 0 || value != 6 ||
	    eac3_read_bits(&br, 1, &value) < 0 || value != 0 ||
	    eac3_read_bits(&br, 5, &bsid) < 0 || bsid <= 10 || bsid > 16)
		return -EINVAL;

	/* dialnorm, followed by mandatory final-dependent compression. */
	if (eac3_read_bits(&br, 5, &value) < 0 ||
	    eac3_read_bits(&br, 1, &value) < 0 || value != 1 ||
	    eac3_read_bits(&br, 8, &value) < 0 ||
	    eac3_read_bits(&br, 1, &value) < 0 || value != 1 ||
	    eac3_read_bits(&br, 16, &value) < 0 || value != expected_chanmap ||
	    eac3_read_bits(&br, 1, &value) < 0 || value != 0 || /* mixmdate */
	    eac3_read_bits(&br, 1, &value) < 0 || value != 0 || /* infomdate */
	    eac3_read_bits(&br, 1, &value) < 0 || value != 0)   /* addbsie */
		return -EINVAL;

	return 0;
}

int steamos_eac3_validate_71_presentation(const uint8_t *payload,
					  size_t payload_bytes)
{
	int err;

	if (!payload || payload_bytes != EAC3_71_PAYLOAD_BYTES)
		return -EINVAL;
	err = steamos_eac3_validate_frame(payload,
					 EAC3_INDEPENDENT_768_BYTES);
	if (err < 0)
		return err;
	/* The independently decodable portion must be 3/2+LFE (5.1). */
	if (((payload[4] >> 1) & 0x07) != 7 || !(payload[4] & 0x01))
		return -EINVAL;
	return steamos_eac3_validate_dependent_frame(
		payload + EAC3_INDEPENDENT_768_BYTES,
		EAC3_DEPENDENT_512_BYTES, EAC3_71_DEPENDENT_CHANMAP);
}

#define EAC3_MINUS_3DB_Q15 23170
#define EAC3_MINUS_3DB_Q30 759250125LL

int16_t steamos_eac3_downmix_s16(int16_t side, int16_t rear)
{
	int64_t value = ((int64_t)side + rear) * EAC3_MINUS_3DB_Q15;

	value = value >= 0 ?
		(value + (1LL << 14)) / (1LL << 15) :
		(value - (1LL << 14)) / (1LL << 15);
	if (value > INT16_MAX)
		return INT16_MAX;
	if (value < INT16_MIN)
		return INT16_MIN;
	return (int16_t)value;
}

int32_t steamos_eac3_downmix_s32(int32_t side, int32_t rear)
{
	int64_t value = ((int64_t)side + rear) * EAC3_MINUS_3DB_Q30;

	value = value >= 0 ?
		(value + (1LL << 29)) / (1LL << 30) :
		(value - (1LL << 29)) / (1LL << 30);
	if (value > INT32_MAX)
		return INT32_MAX;
	if (value < INT32_MIN)
		return INT32_MIN;
	return (int32_t)value;
}

float steamos_eac3_downmix_float(float side, float rear)
{
	float value = (side + rear) * 0.70710678118654752440f;

	if (value != value)
		return 0.0f;
	if (value > 1.0f)
		return 1.0f;
	if (value < -1.0f)
		return -1.0f;
	return value;
}

void steamos_eac3_route_71_s16(const int16_t src[8], int16_t independent[6],
			       int16_t dependent[4])
{
	independent[0] = src[0]; /* FL */
	independent[1] = src[1]; /* FR */
	independent[2] = src[4]; /* FC */
	independent[3] = src[5]; /* LFE */
	independent[4] = steamos_eac3_downmix_s16(src[6], src[2]); /* SL + RL */
	independent[5] = steamos_eac3_downmix_s16(src[7], src[3]); /* SR + RR */
	dependent[0] = src[6]; /* SL */
	dependent[1] = src[7]; /* SR */
	dependent[2] = src[2]; /* RL */
	dependent[3] = src[3]; /* RR */
}

/*
 * Pack one E-AC-3 presentation into a little-endian, two-channel S16
 * IEC 61937 carrier burst.  Pd is a byte count for E-AC-3.  The odd-byte
 * branch mirrors FFmpeg's muxer even though valid E-AC-3 syncframes are even.
 */
int steamos_eac3_pack_iec61937_le(uint8_t *dst, size_t dst_bytes,
					 const uint8_t *payload,
					 size_t payload_bytes)
{
	size_t i;

	if (!dst || !payload || dst_bytes < EAC3_BURST_BYTES)
		return -EINVAL;
	if (payload_bytes == 0 ||
	    payload_bytes > EAC3_BURST_BYTES - EAC3_BURST_HEADER_BYTES)
		return -EMSGSIZE;

	memset(dst, 0, EAC3_BURST_BYTES);
	dst[0] = 0x72;
	dst[1] = 0xf8;
	dst[2] = 0x1f;
	dst[3] = 0x4e;
	dst[4] = IEC61937_EAC3_DATA_TYPE & 0xff;
	dst[5] = IEC61937_EAC3_DATA_TYPE >> 8;
	dst[6] = payload_bytes & 0xff;
	dst[7] = (payload_bytes >> 8) & 0xff;

	for (i = 0; i + 1 < payload_bytes; i += 2) {
		dst[EAC3_BURST_HEADER_BYTES + i] = payload[i + 1];
		dst[EAC3_BURST_HEADER_BYTES + i + 1] = payload[i];
	}
	if (i < payload_bytes) {
		dst[EAC3_BURST_HEADER_BYTES + i] = 0;
		dst[EAC3_BURST_HEADER_BYTES + i + 1] = payload[i];
	}

	return 0;
}

size_t steamos_eac3_input_frames_for_carrier_ceil(size_t carrier_frames)
{
	return carrier_frames / EAC3_CARRIER_SCALE +
	       !!(carrier_frames % EAC3_CARRIER_SCALE);
}

int steamos_eac3_input_frames_for_carrier_parts_ceil(
	size_t queued_carrier_frames, size_t unwritten_carrier_frames,
	size_t *input_frames)
{
	if (!input_frames)
		return -EINVAL;
	if (queued_carrier_frames >
	    SIZE_MAX - unwritten_carrier_frames)
		return -EOVERFLOW;
	*input_frames = steamos_eac3_input_frames_for_carrier_ceil(
		queued_carrier_frames + unwritten_carrier_frames);
	return 0;
}

int steamos_eac3_scale_start_threshold(
	size_t logical_threshold, size_t logical_boundary,
	size_t carrier_boundary, size_t *carrier_threshold)
{
	if (!carrier_threshold || !logical_boundary || !carrier_boundary)
		return -EINVAL;

	/*
	 * ALSA clients use a threshold at or beyond the PCM boundary to disable
	 * automatic start and call snd_pcm_start() themselves.  PipeWire uses
	 * LONG_MAX.  Preserve that semantic instead of multiplying the sentinel.
	 */
	if (logical_threshold >= logical_boundary) {
		*carrier_threshold = carrier_boundary;
		return 0;
	}
	if (logical_threshold > carrier_boundary / EAC3_CARRIER_SCALE)
		return -EOVERFLOW;

	*carrier_threshold = logical_threshold * EAC3_CARRIER_SCALE;
	return 0;
}

static unsigned int eld_rate_bit(unsigned int rate)
{
	switch (rate) {
	case 32000:
		return 1U << 0;
	case 44100:
		return 1U << 1;
	case 48000:
		return 1U << 2;
	case 88200:
		return 1U << 3;
	case 96000:
		return 1U << 4;
	case 176400:
		return 1U << 5;
	case 192000:
		return 1U << 6;
	default:
		return 0;
	}
}

int steamos_eac3_eld_supports(const uint8_t *eld, size_t eld_bytes,
			      unsigned int channels, unsigned int rate)
{
	size_t baseline_bytes;
	size_t sad_offset;
	unsigned int mnl;
	unsigned int sad_count;
	unsigned int speaker_allocation;
	unsigned int rate_bit;
	unsigned int version;
	unsigned int i;
	int matching_sad = 0;

	if (!eld || eld_bytes < CEA_ELD_FIXED_BYTES || channels == 0)
		return 0;
	version = (eld[CEA_ELD_VERSION_OFFSET] >> CEA_ELD_VERSION_SHIFT) &
		CEA_ELD_VERSION_MASK;
	if (version != CEA_ELD_VERSION_CEA861D &&
	    version != CEA_ELD_VERSION_PARTIAL)
		return 0;

	baseline_bytes = CEA_ELD_HEADER_BYTES +
		(size_t)eld[CEA_ELD_BASELINE_LENGTH_OFFSET] * 4U;
	if (baseline_bytes < CEA_ELD_FIXED_BYTES || baseline_bytes > eld_bytes)
		return 0;
	mnl = eld[CEA_ELD_MNL_OFFSET] & CEA_ELD_MNL_MASK;
	if (mnl > CEA_ELD_MNL_MAX)
		return 0;

	rate_bit = eld_rate_bit(rate);
	if (!rate_bit)
		return 0;

	sad_count = (eld[CEA_ELD_SAD_COUNT_OFFSET] >>
		     CEA_ELD_SAD_COUNT_SHIFT) & CEA_ELD_SAD_COUNT_MASK;
	sad_offset = CEA_ELD_FIXED_BYTES + mnl;
	if (sad_count == 0 || sad_offset > baseline_bytes ||
	    sad_count > (baseline_bytes - sad_offset) / 3U)
		return 0;

	speaker_allocation =
		eld[CEA_ELD_SPEAKER_OFFSET] & CEA_ELD_SPEAKER_MASK;

	for (i = 0; i < sad_count; ++i) {
		const uint8_t *sad = eld + sad_offset + i * 3U;
		unsigned int coding_type = (sad[0] >> 3) & 0x0f;
		unsigned int sad_channels = (sad[0] & 0x07) + 1U;

		if (coding_type == CEA_SAD_EAC3_CODING_TYPE &&
		    sad_channels >= channels && (sad[1] & rate_bit)) {
			matching_sad = 1;
			break;
		}
	}
	if (!matching_sad)
		return 0;

	/*
	 * Match Linux snd_parse_eld(): a zero raw speaker allocation with one
	 * or more SADs means the layout was not retrievable, so it must not by
	 * itself prohibit multichannel playback.  We reach this point only after
	 * positively matching an E-AC-3 SAD for every requested channel and the
	 * requested rate.  A present but incomplete allocation remains fail-closed.
	 */
	if (channels >= 8 && speaker_allocation &&
	    (speaker_allocation & CEA_ELD_SPEAKER_71_SURROUNDS) !=
	    CEA_ELD_SPEAKER_71_SURROUNDS)
		return 0;

	return 1;
}

static int read_ctl_boolean(snd_ctl_t *ctl, snd_ctl_elem_iface_t iface,
			    unsigned int device, const char *name, int *value)
{
	snd_ctl_elem_value_t *elem;
	int err;

	snd_ctl_elem_value_alloca(&elem);
	snd_ctl_elem_value_set_interface(elem, iface);
	snd_ctl_elem_value_set_device(elem, device);
	snd_ctl_elem_value_set_name(elem, name);
	err = snd_ctl_elem_read(ctl, elem);
	if (err < 0)
		return err;
	*value = !!snd_ctl_elem_value_get_boolean(elem, 0);
	return 0;
}

static int eac3_sink_supports_format(int card_index, unsigned int device,
				      unsigned int channels,
				      unsigned int rate)
{
	snd_ctl_elem_info_t *info;
	snd_ctl_elem_id_t *id;
	snd_ctl_elem_value_t *value;
	snd_ctl_t *ctl = NULL;
	uint8_t eld[256];
	char ctl_name[32];
	char jack_name[64];
	unsigned int count;
	unsigned int i;
	int jack_present;
	int err;

	if (card_index < 0)
		return -EINVAL;

	snprintf(ctl_name, sizeof(ctl_name), "hw:%d", card_index);
	err = snd_ctl_open(&ctl, ctl_name, SND_CTL_NONBLOCK);
	if (err < 0)
		return err;

	snprintf(jack_name, sizeof(jack_name), "HDMI/DP,pcm=%u Jack", device);
	err = read_ctl_boolean(ctl, SND_CTL_ELEM_IFACE_CARD, 0, jack_name,
			       &jack_present);
	if (err < 0 || !jack_present) {
		err = err < 0 ? err : -ENODEV;
		goto out;
	}

	snd_ctl_elem_info_alloca(&info);
	snd_ctl_elem_info_set_interface(info, SND_CTL_ELEM_IFACE_PCM);
	snd_ctl_elem_info_set_device(info, device);
	snd_ctl_elem_info_set_name(info, "ELD");
	err = snd_ctl_elem_info(ctl, info);
	if (err < 0)
		goto out;
	if (snd_ctl_elem_info_get_type(info) != SND_CTL_ELEM_TYPE_BYTES) {
		err = -EINVAL;
		goto out;
	}

	count = snd_ctl_elem_info_get_count(info);
	if (count == 0 || count > sizeof(eld)) {
		err = -EINVAL;
		goto out;
	}

	snd_ctl_elem_value_alloca(&value);
	snd_ctl_elem_id_alloca(&id);
	snd_ctl_elem_info_get_id(info, id);
	snd_ctl_elem_value_set_id(value, id);
	err = snd_ctl_elem_read(ctl, value);
	if (err < 0)
		goto out;
	for (i = 0; i < count; ++i)
		eld[i] = snd_ctl_elem_value_get_byte(value, i);

	err = steamos_eac3_eld_supports(eld, count, channels, rate) ?
		0 : -ENOTSUP;

out:
	snd_ctl_close(ctl);
	return err;
}

#ifdef USE_AVCODEC_FRAME
#define use_planar(rec)		(rec)->is_planar
#else
#define use_planar(rec)		0
#endif

#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(58, 91, 0)
static int do_encode(AVCodecContext *avctx, AVFrame *frame, AVPacket *pkt,
		     uint8_t *dst, size_t dst_size)
{
	int ret;

	ret = avcodec_send_frame(avctx, frame);
	if (ret < 0)
		return -EINVAL;
	ret = avcodec_receive_packet(avctx, pkt);
	if (ret < 0)
		return -EINVAL;

	if (pkt->size <= 0 || (size_t)pkt->size > dst_size) {
		av_packet_unref(pkt);
		return -EMSGSIZE;
	}
	memcpy(dst, pkt->data, pkt->size);
	ret = pkt->size;
	av_packet_unref(pkt);

	return ret;
}
#elif LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(53, 34, 0)
static int do_encode(AVCodecContext *avctx, AVFrame *frame,
		     uint8_t *dst, size_t dst_size)
{
	AVPacket pkt = {
		.data = dst,
		.size = dst_size
	};
	int ret, got_frame;

	ret = avcodec_encode_audio2(avctx, &pkt, frame, &got_frame);
	if (ret < 0 || !got_frame)
		return -EINVAL;

	return pkt.size;
}
#else
static int do_encode(AVCodecContext *avctx, void *inbuf,
		     uint8_t *dst, size_t dst_size)
{
	int ret = avcodec_encode_audio(avctx, dst, dst_size, inbuf);
	if (ret < 0)
		return -EINVAL;

	return ret;
}
#endif

/* Convert one 48 kHz PCM frame to one 192 kHz IEC 61937 burst. */
static int convert_data(struct eac3_ctx *rec)
{
	uint8_t *payload = rec->outbuf1 + EAC3_BURST_HEADER_BYTES;
	size_t payload_capacity = rec->outbuf_size - EAC3_BURST_HEADER_BYTES;
	int out_bytes;
	int dep_bytes = 0;
	int err;

#ifdef USE_AVCODEC_PACKET_ALLOC
	out_bytes = do_encode(rec->avctx, rec->frame, rec->pkt, payload,
			      payload_capacity);
#elif defined(USE_AVCODEC_FRAME)
	out_bytes = do_encode(rec->avctx, rec->frame, payload,
			      payload_capacity);
#else
	out_bytes = do_encode(rec->avctx, rec->inbuf, payload,
			      payload_capacity);
#endif
	if (out_bytes < 0)
		return out_bytes;

	err = steamos_eac3_validate_frame(payload, out_bytes);
	if (err < 0)
		return err;

	if (rec->channels == 8) {
		if ((size_t)out_bytes > payload_capacity)
			return -EMSGSIZE;
#ifdef USE_AVCODEC_PACKET_ALLOC
		dep_bytes = do_encode(rec->dep_avctx, rec->dep_frame,
				      rec->dep_pkt, payload + out_bytes,
				      payload_capacity - out_bytes);
#elif defined(USE_AVCODEC_FRAME)
		dep_bytes = do_encode(rec->dep_avctx, rec->dep_frame,
				      payload + out_bytes,
				      payload_capacity - out_bytes);
#else
		dep_bytes = do_encode(rec->dep_avctx, rec->dep_inbuf,
				      payload + out_bytes,
				      payload_capacity - out_bytes);
#endif
		if (dep_bytes < 0)
			return dep_bytes;
		if (out_bytes != EAC3_INDEPENDENT_768_BYTES ||
		    dep_bytes != EAC3_DEPENDENT_512_BYTES)
			return -EINVAL;
		err = steamos_eac3_validate_71_presentation(
			payload, (size_t)out_bytes + dep_bytes);
		if (err < 0)
			return err;
	}

	err = steamos_eac3_pack_iec61937_le(rec->outbuf2,
					   rec->outbuf_size,
					   payload,
					   (size_t)out_bytes + dep_bytes);
	if (err < 0)
		return err;

	rec->outbuf = rec->outbuf2;
	rec->remain = rec->outbuf_size / 4;
	rec->filled = 0;

	return 0;
}

/* write pending encoded data to the slave pcm */
static int write_out_pending(snd_pcm_ioplug_t *io, struct eac3_ctx *rec)
{
	snd_pcm_sframes_t ret;
	unsigned int ofs;
	unsigned int burst_frames = rec->outbuf_size / 4;

	while (rec->remain) {
		ofs = (burst_frames - rec->remain) * 4;
		ret = snd_pcm_writei(rec->slave, rec->outbuf + ofs, rec->remain);
		if (ret < 0) {
			if (ret == -EPIPE)
				io->state = SND_PCM_STATE_XRUN;
			if (ret == -EAGAIN)
				break;
			return ret;
		} else if (! ret)
			break;
		rec->remain -= ret;
	}
	return 0;
}

/*
 * drain callback
 */
#ifdef USE_AVCODEC_FRAME
static void clear_remaining_planar_data(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	unsigned int independent_channels = io->channels == 8 ? 6 : io->channels;
	unsigned int i;

	for (i = 0; i < independent_channels; i++)
		memset(rec->frame->data[i] + rec->filled * rec->src_sample_bytes, 0,
		       (rec->avctx->frame_size - rec->filled) * rec->src_sample_bytes);
	if (io->channels == 8) {
		for (i = 0; i < 4; i++)
			memset(rec->dep_frame->data[i] +
			       rec->filled * rec->src_sample_bytes, 0,
			       (rec->dep_avctx->frame_size - rec->filled) *
			       rec->src_sample_bytes);
	}
}
#else
#define clear_remaining_planar_data(io) /*NOP*/
#endif

static int eac3_drain(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	int err;

	/*
	 * A nonblocking slave may leave part of the previous carrier burst in
	 * outbuf.  Never call convert_data() until that burst is completely
	 * written: both bursts share outbuf2, so conversion would overwrite the
	 * unsent tail.
	 */
	err = write_out_pending(io, rec);
	if (err < 0)
		return err;
	if (rec->remain)
		return -EAGAIN;

	if (rec->filled) {
		/* remaining data must be converted and sent out */
		if (use_planar(rec))
			clear_remaining_planar_data(io);
		else {
			memset((char *)rec->inbuf +
			       rec->filled * (io->channels == 8 ? 6 : io->channels) *
			       rec->src_sample_bytes, 0,
			       (rec->avctx->frame_size - rec->filled) *
			       (io->channels == 8 ? 6 : io->channels) *
			       rec->src_sample_bytes);
			if (io->channels == 8)
				memset((char *)rec->dep_inbuf +
				       rec->filled * 4 * rec->src_sample_bytes, 0,
				       (rec->dep_avctx->frame_size - rec->filled) *
				       4 * rec->src_sample_bytes);
		}
		err = convert_data(rec);
		if (err < 0)
			return err;
	}
	err = write_out_pending(io, rec);
	if (err < 0)
		return err;
	if (rec->remain)
		return -EAGAIN;

	return snd_pcm_drain(rec->slave);
}

/* check whether the areas consist of a continuous interleaved stream */
static int check_interleaved(struct eac3_ctx *rec,
			     const snd_pcm_channel_area_t *areas,
			     unsigned int channels)
{
	unsigned int ch;

	if (channels > 4) /* we need re-routing for 6 channels */
		return 0;

	for (ch = 0; ch < channels; ch++) {
		if (areas[ch].addr != areas[0].addr ||
		    areas[ch].first != ch * rec->src_sample_bits ||
		    areas[ch].step != channels * rec->src_sample_bits)
			return 0;
	}
	return 1;
}

static void *encoder_sample_address(struct eac3_ctx *rec, int dependent,
				    unsigned int channel,
				    unsigned int frame)
{
	unsigned int channels = dependent ? 4 : 6;
	void *inbuf = dependent ? rec->dep_inbuf : rec->inbuf;

#ifdef USE_AVCODEC_FRAME
	AVFrame *avframe = dependent ? rec->dep_frame : rec->frame;

	if (use_planar(rec))
		return avframe->data[channel] +
		       frame * rec->src_sample_bytes;
#endif
	return (char *)inbuf +
	       (frame * channels + channel) * rec->src_sample_bytes;
}

static const void *area_sample_address(const snd_pcm_channel_area_t *area,
				       unsigned int frame)
{
	return (const char *)area->addr +
	       (area->first + frame * area->step) / 8;
}

static int fill_data_71(struct eac3_ctx *rec,
			const snd_pcm_channel_area_t *areas,
			unsigned int offset, unsigned int size)
{
	unsigned int i;
	unsigned int ch;

	if (rec->src_format == SND_PCM_FORMAT_S16) {
		for (i = 0; i < size; ++i) {
			int16_t src[8];
			int16_t independent[6];
			int16_t dependent[4];

			for (ch = 0; ch < 8; ++ch)
				memcpy(&src[ch], area_sample_address(&areas[ch],
					       offset + i), sizeof(src[ch]));
			steamos_eac3_route_71_s16(src, independent, dependent);
			for (ch = 0; ch < 6; ++ch)
				memcpy(encoder_sample_address(rec, 0, ch,
					       rec->filled + i), &independent[ch],
				       sizeof(independent[ch]));
			for (ch = 0; ch < 4; ++ch)
				memcpy(encoder_sample_address(rec, 1, ch,
					       rec->filled + i), &dependent[ch],
				       sizeof(dependent[ch]));
		}
		return 0;
	}

	if (rec->src_format == SND_PCM_FORMAT_S32) {
		for (i = 0; i < size; ++i) {
			int32_t src[8];
			int32_t independent[6];
			int32_t dependent[4];

			for (ch = 0; ch < 8; ++ch)
				memcpy(&src[ch], area_sample_address(&areas[ch],
					       offset + i), sizeof(src[ch]));
			independent[0] = src[0];
			independent[1] = src[1];
			independent[2] = src[4];
			independent[3] = src[5];
			independent[4] = steamos_eac3_downmix_s32(src[6], src[2]);
			independent[5] = steamos_eac3_downmix_s32(src[7], src[3]);
			dependent[0] = src[6];
			dependent[1] = src[7];
			dependent[2] = src[2];
			dependent[3] = src[3];
			for (ch = 0; ch < 6; ++ch)
				memcpy(encoder_sample_address(rec, 0, ch,
					       rec->filled + i), &independent[ch],
				       sizeof(independent[ch]));
			for (ch = 0; ch < 4; ++ch)
				memcpy(encoder_sample_address(rec, 1, ch,
					       rec->filled + i), &dependent[ch],
				       sizeof(dependent[ch]));
		}
		return 0;
	}

	if (rec->src_format == SND_PCM_FORMAT_FLOAT) {
		for (i = 0; i < size; ++i) {
			float src[8];
			float independent[6];
			float dependent[4];

			for (ch = 0; ch < 8; ++ch)
				memcpy(&src[ch], area_sample_address(&areas[ch],
					       offset + i), sizeof(src[ch]));
			independent[0] = src[0];
			independent[1] = src[1];
			independent[2] = src[4];
			independent[3] = src[5];
			independent[4] = steamos_eac3_downmix_float(src[6], src[2]);
			independent[5] = steamos_eac3_downmix_float(src[7], src[3]);
			dependent[0] = src[6];
			dependent[1] = src[7];
			dependent[2] = src[2];
			dependent[3] = src[3];
			for (ch = 0; ch < 6; ++ch)
				memcpy(encoder_sample_address(rec, 0, ch,
					       rec->filled + i), &independent[ch],
				       sizeof(independent[ch]));
			for (ch = 0; ch < 4; ++ch)
				memcpy(encoder_sample_address(rec, 1, ch,
					       rec->filled + i), &dependent[ch],
				       sizeof(dependent[ch]));
		}
		return 0;
	}

	return -EIO;
}

/* Fill the input PCM to the internal buffer until an E-AC-3 frame,
 * then convert and write it out.
 *
 * Returns the number of processed frames.
 */
static int fill_data(snd_pcm_ioplug_t *io,
		     const snd_pcm_channel_area_t *areas,
		     unsigned int offset, unsigned int size,
		     int interleaved)
{
	struct eac3_ctx *rec = io->private_data;
	unsigned int len = rec->avctx->frame_size - rec->filled;
	void *_dst;
	int err;
	static unsigned int ch_index[3][6] = {
		{ 0, 1 },
		{ 0, 1, 2, 3 },
#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(52, 26, 0)
		/* current libavcodec expects SMPTE order */
		{ 0, 1, 4, 5, 2, 3 },
#else
		/* libavcodec older than r18540 expects EAC3 order */
		{ 0, 4, 1, 2, 3, 5 },
#endif
	};

	if ((err = write_out_pending(io, rec)) < 0)
		return err;

	/* If there are still frames left in outbuf, we can't
	 * accept a full eac3 frame, because this would overwrite
	 * the frames in outbuf. This should not happen! The eac3_pointer()
	 * callback should limit the transferred frames correctly. */
	if (rec->remain && len) {
		SNDERR("fill data issue (remain is %i)", rec->remain);
		len--;
	}

	if (size > len)
		size = len;

#ifdef USE_AVCODEC_FRAME
	if (rec->filled == 0) {
		if (av_frame_make_writable(rec->frame) < 0)
			return -ENOMEM;
		if (io->channels == 8 &&
		    av_frame_make_writable(rec->dep_frame) < 0)
			return -ENOMEM;
	}
#endif
	if (io->channels == 8) {
		err = fill_data_71(rec, areas, offset, size);
		if (err < 0)
			return err;
		goto filled;
	}

	_dst = (char *)rec->inbuf +
	       rec->filled * io->channels * rec->src_sample_bytes;
	if (!use_planar(rec) && interleaved) {
		memcpy(_dst, (char *)areas->addr +
		       offset * io->channels * rec->src_sample_bytes,
		       size * io->channels * rec->src_sample_bytes);
	} else if (rec->src_sample_bits == 16) {
		unsigned int i, ch, src_step, dst_step;
		short *src, *dst = _dst, *dst1;

		/* flatten copy to n-channel interleaved */
		dst_step = io->channels;
		for (ch = 0; ch < io->channels; ch++, dst++) {
			const snd_pcm_channel_area_t *ap;
			ap = &areas[ch_index[io->channels / 2 - 1][ch]];
			src = (short *)((char *)ap->addr +
					(ap->first + offset * ap->step) / 8);

#ifdef USE_AVCODEC_FRAME
			if (use_planar(rec) && !interleaved) {
				memcpy(rec->frame->data[ch] + rec->filled * 2, src, size * 2);
				continue;
			}
#endif
			dst1 = dst;
			src_step = ap->step / 16; /* in word */
			for (i = 0; i < size; i++) {
				*dst1 = *src;
				src += src_step;
				dst1 += dst_step;
			}
		}
	} else if (rec->src_sample_bits == 32) {
		unsigned int i, ch, src_step, dst_step;
		int *src, *dst = _dst, *dst1;

		/* flatten copy to n-channel interleaved */
		dst_step = io->channels;
		for (ch = 0; ch < io->channels; ch++, dst++) {
			const snd_pcm_channel_area_t *ap;
			ap = &areas[ch_index[io->channels / 2 - 1][ch]];
			src = (int *)((char *)ap->addr +
					(ap->first + offset * ap->step) / 8);

#ifdef USE_AVCODEC_FRAME
			if (use_planar(rec) && !interleaved) {
				memcpy(rec->frame->data[ch] + rec->filled * 4, src, size * 4);
				continue;
			}
#endif
			dst1 = dst;
			src_step = ap->step / 32; /* in word */
			for (i = 0; i < size; i++) {
				*dst1 = *src;
				src += src_step;
				dst1 += dst_step;
			}
		}
	} else {
		return -EIO;
	}

filled:
	rec->filled += size;
	if (rec->filled == rec->avctx->frame_size) {
		err = convert_data(rec);
		if (err < 0)
			return err;
		err = write_out_pending(io, rec);
		if (err < 0)
			return err;
	}
	return (int)size;
}

/*
 * transfer callback
 */
static snd_pcm_sframes_t eac3_transfer(snd_pcm_ioplug_t *io,
				      const snd_pcm_channel_area_t *areas,
				      snd_pcm_uframes_t offset,
				      snd_pcm_uframes_t size)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_sframes_t result = 0;
	int err = 0;
	int interleaved = check_interleaved(rec, areas, io->channels);

	do {
		err = fill_data(io, areas, offset, size, interleaved);
		if (err <= 0)
			break;
		offset += (unsigned int)err;
		size -= (unsigned int)err;
		result += err;
		rec->pointer += err;
		rec->pointer %= rec->boundary;
	} while (size);
	return result > 0 ? result : err;
}

/*
 * pointer callback
 *
 * Calculate the current position from the available frames of slave PCM
 */
static snd_pcm_sframes_t eac3_pointer(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_sframes_t avail, delay;
	snd_pcm_uframes_t modulus;
	snd_pcm_uframes_t pending;
	snd_pcm_uframes_t position;
	snd_pcm_uframes_t pointer;
	size_t input_pending;
	snd_pcm_state_t state;
	int err;

	state = snd_pcm_state(rec->slave);
	switch (state) {
	case SND_PCM_STATE_RUNNING:
	case SND_PCM_STATE_DRAINING:
		break;
	case SND_PCM_STATE_XRUN:
		return -EPIPE;
	case SND_PCM_STATE_SUSPENDED:
		return -ESTRPIPE;
	default:
		return 0;
	}

	/* Write what we have from outbuf. */
	err = write_out_pending(io, rec);
	if (err < 0)
		return err;

	avail = snd_pcm_avail(rec->slave);
	if (avail < 0)
		return avail;

	/* get buffer delay without additional FIFO information */
	delay = rec->slave_buffer_size - avail;
	while (delay < 0)
		delay += rec->slave_buffer_size;

	/*
	 * The slave counts 192 kHz carrier frames while the ioplug counts
	 * 48 kHz PCM frames.  The queued slave delay and the still-unwritten
	 * tail are fragments of the same carrier timeline, so add them before
	 * applying one ceiling conversion.  Rounding each fragment separately
	 * can overcount by one input frame after a partial write.
	 */
	err = steamos_eac3_input_frames_for_carrier_parts_ceil(
		(size_t)delay, (size_t)rec->remain, &input_pending);
	if (err < 0)
		return err;
	if (input_pending > (snd_pcm_uframes_t)-1 -
			    (snd_pcm_uframes_t)rec->filled)
		return -EOVERFLOW;
	pending = (snd_pcm_uframes_t)input_pending +
		  (snd_pcm_uframes_t)rec->filled;
#ifdef SND_PCM_IOPLUG_FLAG_BOUNDARY_WA
	modulus = rec->boundary;
#else
	modulus = io->buffer_size;
#endif
	if (!modulus)
		return -EIO;

	/*
	 * Both application position and pending audio live on the same ALSA
	 * ring.  Subtract explicitly in that ring so startup and boundary wrap
	 * can never leak a negative value through the pointer callback.
	 */
	pointer = rec->pointer % modulus;
	pending %= modulus;
	if (pointer >= pending)
		position = pointer - pending;
	else
		position = modulus - (pending - pointer);
	return (snd_pcm_sframes_t)position;
}

/* set up the fixed parameters of slave PCM hw_parmas */
static int eac3_slave_hw_params_half(struct eac3_ctx *rec)
{
	int err;

	if ((err = snd_pcm_hw_params_malloc(&rec->hw_params)) < 0)
		return err;

	if ((err = snd_pcm_hw_params_any(rec->slave, rec->hw_params)) < 0) {
		SNDERR("Cannot get slave hw_params");
		goto out;
	}
	if ((err = snd_pcm_hw_params_set_access(rec->slave, rec->hw_params,
						SND_PCM_ACCESS_RW_INTERLEAVED)) < 0) {
		SNDERR("Cannot set slave access RW_INTERLEAVED");
		goto out;
	}
	if ((err = snd_pcm_hw_params_set_channels(rec->slave, rec->hw_params, 2)) < 0) {
		SNDERR("Cannot set slave channels 2");
		goto out;
	}
	if ((err = snd_pcm_hw_params_set_format(rec->slave, rec->hw_params,
						rec->format)) < 0) {
		SNDERR("Cannot set slave format");
		goto out;
	}
	if ((err = snd_pcm_hw_params_set_rate(rec->slave, rec->hw_params,
					      rec->rate * EAC3_CARRIER_SCALE,
					      0)) < 0) {
		SNDERR("Cannot set E-AC-3 carrier rate %u",
		       rec->rate * EAC3_CARRIER_SCALE);
		goto out;
	}
	return 0;

 out:
	snd_pcm_hw_params_free(rec->hw_params);
	rec->hw_params = NULL;
	return err;
}

/*
 * hw_params callback
 *
 * Set up slave PCM according to the current parameters
 */
static int eac3_hw_params(snd_pcm_ioplug_t *io,
			 snd_pcm_hw_params_t *params ATTRIBUTE_UNUSED)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_uframes_t period_size;
	snd_pcm_uframes_t buffer_size;
	int err;

	if (! rec->hw_params) {
		err = eac3_slave_hw_params_half(rec);
		if (err < 0)
			return err;
	}
	if (io->period_size > (snd_pcm_uframes_t)-1 / EAC3_CARRIER_SCALE ||
	    io->buffer_size > (snd_pcm_uframes_t)-1 / EAC3_CARRIER_SCALE)
		return -EOVERFLOW;

	period_size = io->period_size * EAC3_CARRIER_SCALE;
	if ((err = snd_pcm_hw_params_set_period_size_near(rec->slave, rec->hw_params,
							  &period_size, NULL)) < 0) {
		SNDERR("Cannot set slave period size %ld", period_size);
		return err;
	}
	buffer_size = io->buffer_size * EAC3_CARRIER_SCALE;
	if ((err = snd_pcm_hw_params_set_buffer_size_near(rec->slave, rec->hw_params,
							  &buffer_size)) < 0) {
		SNDERR("Cannot set slave buffer size %ld", buffer_size);
		return err;
	}
	if ((err = snd_pcm_hw_params(rec->slave, rec->hw_params)) < 0) {
		SNDERR("Cannot set slave hw_params");
		return err;
	}
	rec->slave_period_size = period_size;
	rec->slave_buffer_size = buffer_size;

	return 0;
}

/*
 * hw_free callback
 */
static int eac3_hw_free(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;

	if (rec->hw_params) {
		snd_pcm_hw_params_free(rec->hw_params);
		rec->hw_params = NULL;
	}
	return snd_pcm_hw_free(rec->slave);
}

/*
 * dump callback
 */
static void eac3_dump(snd_pcm_ioplug_t *io, snd_output_t *out)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_t *pcm = io->pcm;

	snd_output_printf(out, "%s\n", io->name);
	snd_output_printf(out, "Its setup is:\n");
	snd_pcm_dump_setup(pcm, out);
	snd_output_printf(out, "  %-13s: %s\n", "av_format", av_get_sample_fmt_name(rec->av_format));
	snd_output_printf(out, "  %-13s: %i\n", "av_frame_size", rec->avctx ? rec->avctx->frame_size : -1);
	snd_output_printf(out, "  %-13s: %i\n", "remain", rec->remain);
	snd_output_printf(out, "  %-13s: %i\n", "filled", rec->filled);
	snd_output_printf(out, "Slave: ");
	snd_pcm_dump(rec->slave, out);
}

/*
 * sw_params callback
 *
 * Set up slave PCM sw_params
 */
static int eac3_sw_params(snd_pcm_ioplug_t *io, snd_pcm_sw_params_t *params)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_sw_params_t *sparams;
	snd_pcm_uframes_t avail_min, start_threshold;
	snd_pcm_uframes_t slave_boundary, slave_start_threshold;
	snd_pcm_sframes_t len;
	size_t scaled_start_threshold;
	int err;

	if ((err = snd_pcm_sw_params_get_avail_min(params, &avail_min)) < 0 ||
	    (err = snd_pcm_sw_params_get_start_threshold(
		    params, &start_threshold)) < 0 ||
	    (err = snd_pcm_sw_params_get_boundary(
		    params, &rec->boundary)) < 0)
		return err;

	if (avail_min > (snd_pcm_uframes_t)-1 / EAC3_CARRIER_SCALE)
		return -EOVERFLOW;

	avail_min *= EAC3_CARRIER_SCALE;
	len = avail_min;
	len += (snd_pcm_sframes_t)rec->slave_buffer_size -
	       (snd_pcm_sframes_t)(io->buffer_size * EAC3_CARRIER_SCALE);
	if (len < 0)
		avail_min = EAC3_CARRIER_SCALE;
	else
		avail_min = len;
	snd_pcm_sw_params_alloca(&sparams);
	if ((err = snd_pcm_sw_params_current(rec->slave, sparams)) < 0 ||
	    (err = snd_pcm_sw_params_get_boundary(
		    sparams, &slave_boundary)) < 0)
		return err;
	err = steamos_eac3_scale_start_threshold(
		(size_t)start_threshold, (size_t)rec->boundary,
		(size_t)slave_boundary, &scaled_start_threshold);
	if (err < 0)
		return err;
	slave_start_threshold = (snd_pcm_uframes_t)scaled_start_threshold;
	if ((err = snd_pcm_sw_params_set_avail_min(
		    rec->slave, sparams, avail_min)) < 0 ||
	    (err = snd_pcm_sw_params_set_start_threshold(
		    rec->slave, sparams, slave_start_threshold)) < 0)
		return err;

	return snd_pcm_sw_params(rec->slave, sparams);
}

/*
 * start and stop callbacks - just trigger slave PCM
 */
static int eac3_start(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;

	/* When trying to start a PCM that's already running, the result is
	   EBADFD. We might have implicitly started the buffer by filling it
	   up, so just ignore this request if we're already running. */
	if (snd_pcm_state(rec->slave) == SND_PCM_STATE_RUNNING)
		return 0;

	return snd_pcm_start(rec->slave);
}

static int eac3_stop(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;

	return snd_pcm_drop(rec->slave);
}

/* release resources */
static void eac3_free(struct eac3_ctx *rec)
{
	if (rec->dep_avctx) {
		#if HAVE_AVCODEC_FREE_CONTEXT
			avcodec_free_context(&rec->dep_avctx);
		#else
			avcodec_close(rec->dep_avctx);
			av_free(rec->dep_avctx);
			rec->dep_avctx = NULL;
		#endif
	}
	if (rec->avctx) {
		#if HAVE_AVCODEC_FREE_CONTEXT
			avcodec_free_context(&rec->avctx);
		#else
			avcodec_close(rec->avctx);
			av_free(rec->avctx);
			rec->avctx = NULL;
		#endif
	}

#ifdef USE_AVCODEC_FRAME
#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(58, 91, 0)
	if (rec->frame)
		av_freep(&rec->frame->data[0]);
	if (rec->dep_frame)
		av_freep(&rec->dep_frame->data[0]);
#endif
#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(54, 28, 0)
	av_frame_free(&rec->frame);
	av_frame_free(&rec->dep_frame);
#else
	av_freep(&rec->frame);
	av_freep(&rec->dep_frame);
#endif
#else /* USE_AVCODEC_FRAME */
	free(rec->inbuf);
	rec->inbuf = NULL;
	free(rec->dep_inbuf);
	rec->dep_inbuf = NULL;
#endif /* USE_AVCODEC_FRAME */

#ifdef USE_AVCODEC_PACKET_ALLOC
	av_packet_free(&rec->pkt);
	av_packet_free(&rec->dep_pkt);
#endif
	free(rec->outbuf2);
	rec->outbuf2 = NULL;
	free(rec->outbuf1);
	rec->outbuf1 = NULL;
}

/*
 * prepare callback
 *
 * Allocate internal buffers and set up libavcodec
 */

#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(52, 3, 0)
static void set_channel_layout(AVCodecContext *avctx, unsigned int channels)
{
#if HAVE_CH_LAYOUT
	switch (channels) {
	case 2:
		avctx->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
		break;
	case 4:
		avctx->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_QUAD;
		break;
	case 6:
		avctx->ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1;
		break;
	default:
		break;
	}
#else
	switch (channels) {
	case 2:
		avctx->channel_layout = AV_CH_LAYOUT_STEREO;
		break;
	case 4:
		avctx->channel_layout = AV_CH_LAYOUT_QUAD;
		break;
	case 6:
		avctx->channel_layout = AV_CH_LAYOUT_5POINT1;
		break;
	default:
		break;
	}
#endif
}
#else
#define set_channel_layout(avctx, channels) /* NOP */
#endif

static int alloc_input_buffer(struct eac3_ctx *rec, AVCodecContext *avctx,
			      unsigned int channels ATTRIBUTE_UNUSED,
			      int dependent)
{
	void **inbuf = dependent ? &rec->dep_inbuf : &rec->inbuf;
#ifdef USE_AVCODEC_FRAME
	AVFrame **framep = dependent ? &rec->dep_frame : &rec->frame;
	AVFrame *frame = av_frame_alloc();

	if (!frame)
		return -ENOMEM;
	*framep = frame;
	frame->nb_samples = avctx->frame_size;
#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(58, 91, 0)
	frame->format = avctx->sample_fmt;
#if HAVE_CH_LAYOUT
	if (av_channel_layout_copy(&frame->ch_layout, &avctx->ch_layout) < 0)
		return -ENOMEM;
#else
	frame->channels = avctx->channels;
	frame->channel_layout = avctx->channel_layout;
#endif
	if (av_frame_get_buffer(frame, 0))
		return -ENOMEM;
#else
	if (av_samples_alloc(frame->data, frame->linesize,
			     channels, avctx->frame_size,
			     avctx->sample_fmt, 0) < 0)
		return -ENOMEM;
#endif
	*inbuf = frame->data[0];
#else
	*inbuf = malloc(avctx->frame_size * channels * rec->src_sample_bytes);
#endif
	if (!*inbuf)
		return -ENOMEM;
	return 0;
}

static int eac3_prepare(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	unsigned int independent_channels = io->channels == 8 ? 6 : io->channels;
	int err;

	eac3_free(rec);

	err = eac3_sink_supports_format(rec->card_index, rec->device,
					 rec->channels, rec->rate);
	if (err < 0) {
		SNDERR("HDMI PCM %d,%u no longer advertises E-AC-3 %u-channel/%u-Hz support",
		       rec->card_index, rec->device, rec->channels, rec->rate);
		return err;
	}

#ifdef USE_AVCODEC_FRAME
	rec->avctx = avcodec_alloc_context3(rec->codec);
#else
	rec->avctx = avcodec_alloc_context();
#endif
	if (!rec->avctx)
		return -ENOMEM;

	rec->avctx->bit_rate = rec->bitrate * 1000;
	rec->avctx->sample_rate = io->rate;
#if HAVE_CH_LAYOUT
	rec->avctx->ch_layout.nb_channels = independent_channels;
#else
	rec->avctx->channels = independent_channels;
#endif
	rec->avctx->sample_fmt = rec->av_format;

	set_channel_layout(rec->avctx, independent_channels);


#ifdef USE_AVCODEC_FRAME
	err = avcodec_open2(rec->avctx, rec->codec, NULL);
#else
	err = avcodec_open(rec->avctx, rec->codec);
#endif
	if (err < 0)
		return -EINVAL;
	if (rec->avctx->frame_size != EAC3_FRAME_SIZE) {
		SNDERR("E-AC-3 encoder returned unsupported frame size %d",
		       rec->avctx->frame_size);
		return -EINVAL;
	}

	if (io->channels == 8) {
#ifdef USE_AVCODEC_FRAME
		rec->dep_avctx = avcodec_alloc_context3(rec->codec);
#else
		rec->dep_avctx = avcodec_alloc_context();
#endif
		if (!rec->dep_avctx)
			return -ENOMEM;
		rec->dep_avctx->bit_rate = rec->dependent_bitrate * 1000;
		rec->dep_avctx->sample_rate = io->rate;
#if HAVE_CH_LAYOUT
		rec->dep_avctx->ch_layout.nb_channels = 4;
#else
		rec->dep_avctx->channels = 4;
#endif
		rec->dep_avctx->sample_fmt = rec->av_format;
		set_channel_layout(rec->dep_avctx, 4);
		if (av_opt_set_int(rec->dep_avctx->priv_data,
				   "dependent_substream", 1, 0) < 0 ||
		    av_opt_set_int(rec->dep_avctx->priv_data, "dep_chanmap",
				   EAC3_71_DEPENDENT_CHANMAP, 0) < 0) {
			SNDERR("FFmpeg E-AC-3 encoder lacks required dependent-substream options");
			return -ENOTSUP;
		}
#ifdef USE_AVCODEC_FRAME
		err = avcodec_open2(rec->dep_avctx, rec->codec, NULL);
#else
		err = avcodec_open(rec->dep_avctx, rec->codec);
#endif
		if (err < 0) {
			SNDERR("Cannot open FFmpeg E-AC-3 dependent-substream encoder");
			return -EINVAL;
		}
		if (rec->dep_avctx->frame_size != EAC3_FRAME_SIZE) {
			SNDERR("E-AC-3 dependent encoder returned unsupported frame size %d",
			       rec->dep_avctx->frame_size);
			return -EINVAL;
		}
	}

#ifdef USE_AVCODEC_PACKET_ALLOC
	rec->pkt = av_packet_alloc();
	if (!rec->pkt)
		return -ENOMEM;
	if (io->channels == 8) {
		rec->dep_pkt = av_packet_alloc();
		if (!rec->dep_pkt)
			return -ENOMEM;
	}
#endif

	rec->outbuf_size = EAC3_BURST_BYTES;
	rec->outbuf1 = malloc(rec->outbuf_size + AV_INPUT_BUFFER_PADDING_SIZE);
	if (! rec->outbuf1)
		return -ENOMEM;
	memset(rec->outbuf1 + rec->outbuf_size, 0, AV_INPUT_BUFFER_PADDING_SIZE);

	rec->outbuf2 = malloc(rec->outbuf_size);
	if (!rec->outbuf2)
		return -ENOMEM;

	if (alloc_input_buffer(rec, rec->avctx, independent_channels, 0))
		return -ENOMEM;
	if (io->channels == 8 &&
	    alloc_input_buffer(rec, rec->dep_avctx, 4, 1))
		return -ENOMEM;

	rec->pointer = 0;
	rec->remain = 0;
	rec->filled = 0;

	return snd_pcm_prepare(rec->slave);
}

/*
 * poll-related callbacks - just pass to slave PCM
 */
static int eac3_poll_descriptors_count(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	return snd_pcm_poll_descriptors_count(rec->slave);
}

static int eac3_poll_descriptors(snd_pcm_ioplug_t *io, struct pollfd *pfd,
				unsigned int space)
{
	struct eac3_ctx *rec = io->private_data;
	return snd_pcm_poll_descriptors(rec->slave, pfd, space);
}

static int eac3_poll_revents(snd_pcm_ioplug_t *io, struct pollfd *pfd,
			    unsigned int nfds, unsigned short *revents)
{
	struct eac3_ctx *rec = io->private_data;
	return snd_pcm_poll_descriptors_revents(rec->slave, pfd, nfds, revents);
}

/*
 * close callback
 */
static int eac3_close(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_t *slave = rec->slave;

	if (rec->hw_params) {
		snd_pcm_hw_params_free(rec->hw_params);
		rec->hw_params = NULL;
	}
	eac3_free(rec);
	free(rec);
	if (slave)
		return snd_pcm_close(slave);
	return 0;
}

#if SND_PCM_IOPLUG_VERSION >= 0x10002
static unsigned int chmap4[4] = {
	SND_CHMAP_FL, SND_CHMAP_FR,
	SND_CHMAP_RL, SND_CHMAP_RR,
};
static unsigned int chmap6[6] = {
	SND_CHMAP_FL, SND_CHMAP_FR,
	SND_CHMAP_RL, SND_CHMAP_RR,
	SND_CHMAP_FC, SND_CHMAP_LFE,
};
static unsigned int chmap8[8] = {
	SND_CHMAP_FL, SND_CHMAP_FR,
	SND_CHMAP_RL, SND_CHMAP_RR,
	SND_CHMAP_FC, SND_CHMAP_LFE,
	SND_CHMAP_SL, SND_CHMAP_SR,
};

static snd_pcm_chmap_query_t **eac3_query_chmaps(snd_pcm_ioplug_t *io)
{
	struct eac3_ctx *rec = io->private_data;
	snd_pcm_chmap_query_t **maps;
	int map_count = rec->channels == 8 ? 1 : 3;
	int i;

	maps = calloc(map_count + 1, sizeof(void *));
	if (!maps)
		return NULL;
	for (i = 0; i < map_count; i++) {
		snd_pcm_chmap_query_t *p;
		unsigned int channels = rec->channels == 8 ? 8 : (i + 1) * 2;

		p = maps[i] = calloc(channels + 2, sizeof(int));
		if (!p) {
			snd_pcm_free_chmaps(maps);
			return NULL;
		}
		p->type = SND_CHMAP_TYPE_FIXED;
		p->map.channels = channels;
		memcpy(p->map.pos, rec->channels == 8 ? chmap8 :
		       (i < 2 ? chmap4 : chmap6),
		       channels * sizeof(int));
	}
	return maps;
}

static snd_pcm_chmap_t *eac3_get_chmap(snd_pcm_ioplug_t *io)
{
	snd_pcm_chmap_t *map;

	if ((io->channels % 2) || io->channels < 2 || io->channels > 8)
		return NULL;
	map = malloc((io->channels + 1) * sizeof(int));
	if (!map)
		return NULL;
	map->channels = io->channels;
	memcpy(map->pos, io->channels < 6 ? chmap4 :
	       (io->channels == 6 ? chmap6 : chmap8),
	       io->channels * sizeof(int));
	return map;
}
#endif /* SND_PCM_IOPLUG_VERSION >= 0x10002 */

/*
 * callback table
 */
static snd_pcm_ioplug_callback_t eac3_ops = {
	.start = eac3_start,
	.stop = eac3_stop,
	.pointer = eac3_pointer,
	.transfer = eac3_transfer,
	.close = eac3_close,
	.hw_params = eac3_hw_params,
	.hw_free = eac3_hw_free,
	.dump = eac3_dump,
	.sw_params = eac3_sw_params,
	.prepare = eac3_prepare,
	.drain = eac3_drain,
	.poll_descriptors_count = eac3_poll_descriptors_count,
	.poll_descriptors = eac3_poll_descriptors,
	.poll_revents = eac3_poll_revents,
#if SND_PCM_IOPLUG_VERSION >= 0x10002
	.query_chmaps = eac3_query_chmaps,
	.get_chmap = eac3_get_chmap,
#endif /* SND_PCM_IOPLUG_VERSION >= 0x10002 */
};

/*
 * set up h/w constraints
 *
 * set the period size identical with EAC3 frame size.
 * the max buffer size is calculated from the max buffer size
 * of the slave PCM
 */

#define ARRAY_SIZE(ary)	(sizeof(ary)/sizeof(ary[0]))

static int eac3_set_hw_constraint(struct eac3_ctx *rec)
{
	static unsigned int accesses[] = {
		SND_PCM_ACCESS_MMAP_INTERLEAVED,
		SND_PCM_ACCESS_MMAP_NONINTERLEAVED,
		SND_PCM_ACCESS_RW_INTERLEAVED,
		SND_PCM_ACCESS_RW_NONINTERLEAVED
	};
	static unsigned int accesses_planar[] = {
		SND_PCM_ACCESS_MMAP_NONINTERLEAVED,
		SND_PCM_ACCESS_RW_NONINTERLEAVED
	};
	static struct format {
		int av;
		snd_pcm_format_t alib;
	} formats[] = {
		{ .av = AV_SAMPLE_FMT_S16, .alib = SND_PCM_FORMAT_S16 },
#if LIBAVCODEC_VERSION_INT >= AV_VERSION_INT(52, 95, 0) && USE_AVCODEC_FRAME
		{ .av = AV_SAMPLE_FMT_S16P, .alib = SND_PCM_FORMAT_S16 },
		{ .av = AV_SAMPLE_FMT_S32, .alib = SND_PCM_FORMAT_S32 },
		{ .av = AV_SAMPLE_FMT_S32P, .alib = SND_PCM_FORMAT_S32 },
		{ .av = AV_SAMPLE_FMT_FLTP, .alib = SND_PCM_FORMAT_FLOAT }
#endif
	};
	int err, dir;
	unsigned int i, fmt;
	snd_pcm_uframes_t buffer_max;
	unsigned int period_bytes, max_periods;

	if (use_planar(rec))
		err = snd_pcm_ioplug_set_param_list(&rec->io,
						    SND_PCM_IOPLUG_HW_ACCESS,
						    ARRAY_SIZE(accesses_planar),
						    accesses_planar);
	else
		err = snd_pcm_ioplug_set_param_list(&rec->io,
						    SND_PCM_IOPLUG_HW_ACCESS,
						    ARRAY_SIZE(accesses),
						    accesses);
	if (err < 0)
		return err;

	rec->src_format = SND_PCM_FORMAT_UNKNOWN;
	for (i = 0; i < ARRAY_SIZE(formats); i++)
		if (formats[i].av == rec->av_format) {
			rec->src_format = formats[i].alib;
			break;
		}
	if (rec->src_format == SND_PCM_FORMAT_UNKNOWN) {
		SNDERR("A/V format '%s' is not supported", av_get_sample_fmt_name(rec->av_format));
		return -EINVAL;
	}
	fmt = rec->src_format;
	rec->src_sample_bits = snd_pcm_format_physical_width(rec->src_format);
	rec->src_sample_bytes = rec->src_sample_bits / 8;

	if ((err = snd_pcm_ioplug_set_param_list(&rec->io, SND_PCM_IOPLUG_HW_FORMAT,
						 1, &fmt)) < 0 ||
	    (err = snd_pcm_ioplug_set_param_minmax(&rec->io, SND_PCM_IOPLUG_HW_CHANNELS,
						   rec->channels, rec->channels)) < 0 ||
	    (err = snd_pcm_ioplug_set_param_minmax(&rec->io, SND_PCM_IOPLUG_HW_RATE,
						   rec->rate, rec->rate)) < 0)
		return err;

	if ((err = eac3_slave_hw_params_half(rec)) < 0)
		return err;

	snd_pcm_hw_params_get_buffer_size_max(rec->hw_params, &buffer_max);
	dir = -1;
	snd_pcm_hw_params_get_periods_max(rec->hw_params, &max_periods, &dir);
	period_bytes = EAC3_FRAME_SIZE * rec->src_sample_bytes * rec->channels;
	if (buffer_max / (EAC3_FRAME_SIZE * EAC3_CARRIER_SCALE) <
	    max_periods)
		max_periods = buffer_max /
			      (EAC3_FRAME_SIZE * EAC3_CARRIER_SCALE);
	if (max_periods < 2) {
		SNDERR("HDMI carrier buffer cannot hold two E-AC-3 bursts");
		return -EINVAL;
	}

	if ((err = snd_pcm_ioplug_set_param_minmax(&rec->io, SND_PCM_IOPLUG_HW_PERIOD_BYTES,
						   period_bytes, period_bytes)) < 0 ||
	    (err = snd_pcm_ioplug_set_param_minmax(&rec->io, SND_PCM_IOPLUG_HW_PERIODS,
						   2, max_periods)) < 0)
		return err;

	return 0;
}

static int steamos_eac3_open_impl(snd_pcm_t **pcmp, const char *name,
				  snd_config_t *root ATTRIBUTE_UNUSED,
				  snd_config_t *conf,
				  snd_pcm_stream_t stream, int mode,
				  int paired_71)
{
	snd_config_iterator_t i, next;
	int err;
	const char *card = NULL;
	const char *pcm_string = NULL;
	unsigned int rate = 48000;
	unsigned int bitrate = EAC3_DEFAULT_BITRATE_KBPS;
	unsigned int dependent_bitrate = EAC3_DEPENDENT_BITRATE_KBPS;
	unsigned int channels = paired_71 ? 8 : 6;
	unsigned int device = 3;
	snd_pcm_format_t format = SND_PCM_FORMAT_S16_LE;
	char tmpcard[16];
	struct eac3_ctx *rec;

	if (stream != SND_PCM_STREAM_PLAYBACK) {
		SNDERR("SteamOS E-AC-3 plugins are only for playback");
		return -EINVAL;
	}

	snd_config_for_each(i, next, conf) {
		snd_config_t *n = snd_config_iterator_entry(i);
		const char *id;
		if (snd_config_get_id(n, &id) < 0)
			continue;
		if (strcmp(id, "comment") == 0 || strcmp(id, "type") == 0 || strcmp(id, "hint") == 0)
			continue;
		if (strcmp(id, "card") == 0) {
			if (snd_config_get_string(n, &card) < 0) {
				long val;
				err = snd_config_get_integer(n, &val);
				if (err < 0) {
					SNDERR("Invalid type for %s", id);
					return -EINVAL;
				}
				snprintf(tmpcard, sizeof(tmpcard), "%ld", val);
				card = tmpcard;
			}
			continue;
		}
		if (strcmp(id, "slavepcm") == 0) {
			if (snd_config_get_string(n, &pcm_string) < 0) {
				SNDERR("steamos_eac3 slavepcm must be a string");
				return -EINVAL;
			}
			continue;
		}
		if (strcmp(id, "device") == 0) {
			long val;
			if (snd_config_get_integer(n, &val) < 0 ||
			    val < 0 || val > 31) {
				SNDERR("Invalid HDMI PCM device");
				return -EINVAL;
			}
			device = val;
			continue;
		}
		if (strcmp(id, "rate") == 0) {
			long val;
			if (snd_config_get_integer(n, &val) < 0) {
				SNDERR("Invalid type for %s", id);
				return -EINVAL;
			}
			rate = val;
			if (rate != 48000) {
				SNDERR("E-AC-3 profile rate must be 48000");
				return -EINVAL;
			}
			continue;
		}
		if ((!paired_71 && strcmp(id, "bitrate") == 0) ||
		    (paired_71 && strcmp(id, "base_bitrate") == 0)) {
			long val;
			if (snd_config_get_integer(n, &val) < 0) {
				SNDERR("Invalid type for %s", id);
				return -EINVAL;
			}
			if (val != EAC3_DEFAULT_BITRATE_KBPS) {
				SNDERR("SteamOS E-AC-3 base bitrate must be 768 kbps");
				return -EINVAL;
			}
			bitrate = val;
			continue;
		}
		if (paired_71 && strcmp(id, "dependent_bitrate") == 0) {
			long val;
			if (snd_config_get_integer(n, &val) < 0) {
				SNDERR("Invalid type for %s", id);
				return -EINVAL;
			}
			if (val != EAC3_DEPENDENT_BITRATE_KBPS) {
				SNDERR("SteamOS E-AC-3 dependent bitrate must be 512 kbps");
				return -EINVAL;
			}
			dependent_bitrate = val;
			continue;
		}
		if (strcmp(id, "channels") == 0) {
			long val;
			if (snd_config_get_integer(n, &val) < 0) {
				SNDERR("Invalid type for %s", id);
				return -EINVAL;
			}
			if (val != (paired_71 ? 8 : 6)) {
				SNDERR("SteamOS E-AC-3 profile has an invalid channel count");
				return -EINVAL;
			}
			channels = val;
			continue;
		}
		if (strcmp(id, "format") == 0) {
			const char *str;
			err = snd_config_get_string(n, &str);
			if (err < 0) {
				SNDERR("invalid type for %s", id);
				return -EINVAL;
			}
			format = snd_pcm_format_value(str);
			if (format == SND_PCM_FORMAT_UNKNOWN) {
				SNDERR("unknown format %s", str);
				return -EINVAL;
			}
			if (format != SND_PCM_FORMAT_S16_LE) {
				SNDERR("SteamOS E-AC-3 carrier requires S16_LE");
				return -EINVAL;
			}
			continue;
		}
		SNDERR("Unknown field %s", id);
		return -EINVAL;
	}

	if (!card || !card[0]) {
		SNDERR("SteamOS E-AC-3 profile requires an explicit card");
		return -EINVAL;
	}
	if (!pcm_string || !pcm_string[0]) {
		SNDERR("SteamOS E-AC-3 profile requires an explicit HDMI slave PCM");
		return -EINVAL;
	}
	rec = calloc(1, sizeof(*rec));
	if (! rec) {
		SNDERR("cannot allocate");
		return -ENOMEM;
	}

	rec->src_format = SND_PCM_FORMAT_UNKNOWN;
	rec->rate = rate;
	rec->bitrate = bitrate;
	rec->dependent_bitrate = dependent_bitrate;
	rec->channels = channels;
	rec->format = format;
	rec->device = device;
	rec->card_index = snd_card_get_index(card);
	if (rec->card_index < 0) {
		SNDERR("Cannot resolve ALSA card %s", card);
		err = rec->card_index;
		goto error;
	}

#ifndef USE_AVCODEC_FRAME
	avcodec_init();
#endif
#if LIBAVCODEC_VERSION_INT < AV_VERSION_INT(58, 91, 0)
	avcodec_register_all();
#endif

	rec->codec = avcodec_find_encoder(AV_CODEC_ID_EAC3);
	if (rec->codec == NULL) {
		SNDERR("Cannot find FFmpeg E-AC-3 encoder");
		err = -EINVAL;
		goto error;
	}

	err = eac3_sink_supports_format(rec->card_index, rec->device,
					 rec->channels, rec->rate);
	if (err < 0) {
		SNDERR("HDMI PCM %d,%u does not advertise E-AC-3 %u-channel/%u-Hz support",
		       rec->card_index, rec->device, rec->channels, rec->rate);
		goto error;
	}

	err = snd_pcm_open(&rec->slave, pcm_string, stream, mode);
	if (err < 0)
		goto error;

	rec->io.version = SND_PCM_IOPLUG_VERSION;
	rec->io.name = paired_71 ?
		"SteamOS E-AC-3 7.1 (Dolby Digital Plus) Output Plugin" :
		"SteamOS E-AC-3 5.1 (Dolby Digital Plus) Output Plugin";
	rec->io.mmap_rw = 0;
	rec->io.callback = &eac3_ops;
	rec->io.private_data = rec;
#ifdef SND_PCM_IOPLUG_FLAG_BOUNDARY_WA
	rec->io.flags = SND_PCM_IOPLUG_FLAG_BOUNDARY_WA;
#endif
#ifdef USE_AVCODEC_FRAME
#if LIBAVCODEC_VERSION_MAJOR >= 61
	{
		const void *configs = NULL;
		const enum AVSampleFormat *sample_fmts;
		int config_count = 0;

		err = avcodec_get_supported_config(NULL, rec->codec,
						  AV_CODEC_CONFIG_SAMPLE_FORMAT,
						  0, &configs, &config_count);
		if (err < 0 || !configs || config_count < 1) {
			SNDERR("Cannot query FFmpeg E-AC-3 sample formats");
			goto error;
		}
		sample_fmts = configs;
		rec->av_format = sample_fmts[0];
	}
#else
	rec->av_format = rec->codec->sample_fmts[0];
#endif
	rec->is_planar = av_sample_fmt_is_planar(rec->av_format);
#else
	rec->av_format = AV_SAMPLE_FMT_S16;
#endif

	err = snd_pcm_ioplug_create(&rec->io, name, stream, mode);
	if (err < 0)
		goto error;

	if ((err = eac3_set_hw_constraint(rec)) < 0) {
		snd_pcm_ioplug_delete(&rec->io);
		return err;
	}

	*pcmp = rec->io.pcm;
	return 0;

 error:
	if (rec->slave)
		snd_pcm_close(rec->slave);
	free(rec);
	return err;
}

/* Keep 5.1 and paired 7.1 as separate public ALSA PCM types. */
SND_PCM_PLUGIN_DEFINE_FUNC(steamos_eac3)
{
	return steamos_eac3_open_impl(pcmp, name, root, conf, stream, mode, 0);
}

SND_PCM_PLUGIN_DEFINE_FUNC(steamos_eac3_7_1)
{
	return steamos_eac3_open_impl(pcmp, name, root, conf, stream, mode, 1);
}

SND_PCM_PLUGIN_SYMBOL(steamos_eac3);
SND_PCM_PLUGIN_SYMBOL(steamos_eac3_7_1);
