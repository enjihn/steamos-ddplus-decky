/*
 * Direct contract tests for the framing seams exported by pcm_eac3.c.
 *
 * This executable links the production source into a test binary.  It never
 * opens ALSA and never touches an audio device.
 */

#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../plugin/pcm_eac3_test.h"

#define TEST_FRAME_BYTES 128U
#define TEST_71_BASE_BYTES 3072U
#define TEST_71_DEPENDENT_BYTES 2048U
#define TEST_71_PAYLOAD_BYTES (TEST_71_BASE_BYTES + TEST_71_DEPENDENT_BYTES)
#define TEST_71_CHANMAP 0x1a00U

static int failures;

#define CHECK(condition, message)					\
	do {								\
		if (!(condition)) {					\
			fprintf(stderr, "FAIL: %s\n", (message));	\
			failures++;					\
		}							\
	} while (0)

static void make_independent_frame(uint8_t *frame, size_t frame_bytes)
{
	unsigned int words_minus_one = frame_bytes / 2U - 1U;
	size_t i;

	memset(frame, 0, frame_bytes);
	frame[0] = 0x0b;
	frame[1] = 0x77;
	/* independent stream 0 and the top three frame-size bits */
	frame[2] = (words_minus_one >> 8) & 0x07;
	frame[3] = words_minus_one & 0xff;
	/* fscod=0 (48 kHz), numblkscod=3 (six blocks), 5.1 metadata bits */
	frame[4] = 0x3f;
	frame[5] = 16U << 3;
	for (i = 6; i < frame_bytes; ++i)
		frame[i] = (uint8_t)(i * 37U + 11U);
}

static void make_valid_frame(uint8_t frame[TEST_FRAME_BYTES])
{
	make_independent_frame(frame, TEST_FRAME_BYTES);
}

static void set_bits(uint8_t *data, size_t bit_offset, unsigned int count,
		     unsigned int value)
{
	unsigned int i;

	for (i = 0; i < count; ++i) {
		size_t bit = bit_offset + i;
		unsigned int shift = count - i - 1U;
		uint8_t mask = (uint8_t)(1U << (7U - bit % 8U));

		if ((value >> shift) & 1U)
			data[bit / 8U] |= mask;
		else
			data[bit / 8U] &= (uint8_t)~mask;
	}
}

static void make_dependent_frame(uint8_t *frame, size_t frame_bytes,
				 unsigned int chanmap)
{
	unsigned int words_minus_one = frame_bytes / 2U - 1U;

	memset(frame, 0, frame_bytes);
	set_bits(frame, 0, 16, 0x0b77);       /* syncword */
	set_bits(frame, 16, 2, 1);            /* strmtyp: dependent */
	set_bits(frame, 18, 3, 0);            /* substreamid */
	set_bits(frame, 21, 11, words_minus_one);
	set_bits(frame, 32, 2, 0);            /* fscod: 48 kHz */
	set_bits(frame, 34, 2, 3);            /* numblkscod: six blocks */
	set_bits(frame, 36, 3, 6);            /* acmod: 2/2 (4.0) */
	set_bits(frame, 39, 1, 0);            /* no LFE */
	set_bits(frame, 40, 5, 16);           /* E-AC-3 bsid */
	set_bits(frame, 45, 5, 31);           /* dialnorm */
	set_bits(frame, 50, 1, 1);            /* final-dependent compre */
	set_bits(frame, 51, 8, 0);            /* no compression gain */
	set_bits(frame, 59, 1, 1);            /* chanmape */
	set_bits(frame, 60, 16, chanmap);      /* transmitted chanmap */
}

static void test_frame_validation(void)
{
	uint8_t valid[TEST_FRAME_BYTES];
	uint8_t changed[TEST_FRAME_BYTES];

	make_valid_frame(valid);
	CHECK(steamos_eac3_validate_frame(valid, sizeof(valid)) == 0,
	      "valid 48 kHz six-block independent E-AC-3 frame rejected");
	CHECK(steamos_eac3_validate_frame(NULL, sizeof(valid)) < 0,
	      "NULL frame accepted");
	CHECK(steamos_eac3_validate_frame(valid, 5) < 0,
	      "short frame accepted");
	CHECK(steamos_eac3_validate_frame(valid, sizeof(valid) - 1) < 0,
	      "odd or truncated frame accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[0] = 0x77;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "bad syncword accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[2] |= 1U << 6;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "dependent E-AC-3 stream accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[2] |= 1U << 3;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "nonzero E-AC-3 substream accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[3]--;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "declared-size mismatch accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[4] = 0x7f;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "non-48-kHz E-AC-3 frame accepted");

	memcpy(changed, valid, sizeof(changed));
	changed[4] = 0x2f;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "three-block E-AC-3 frame accepted without aggregation");

	memcpy(changed, valid, sizeof(changed));
	changed[5] = 10U << 3;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "AC-3 bsid accepted as E-AC-3");

	memcpy(changed, valid, sizeof(changed));
	changed[5] = 17U << 3;
	CHECK(steamos_eac3_validate_frame(changed, sizeof(changed)) < 0,
	      "reserved bsid above 16 accepted as E-AC-3");
}

static void test_dependent_and_pair_validation(void)
{
	uint8_t base[TEST_71_BASE_BYTES];
	uint8_t dependent[TEST_71_DEPENDENT_BYTES];
	uint8_t changed[TEST_71_DEPENDENT_BYTES];
	uint8_t presentation[TEST_71_PAYLOAD_BYTES];
	uint8_t reordered[TEST_71_PAYLOAD_BYTES];

	make_independent_frame(base, sizeof(base));
	make_dependent_frame(dependent, sizeof(dependent), TEST_71_CHANMAP);
	memcpy(presentation, base, sizeof(base));
	memcpy(presentation + sizeof(base), dependent, sizeof(dependent));

	CHECK(steamos_eac3_validate_dependent_frame(
		      dependent, sizeof(dependent), TEST_71_CHANMAP) == 0,
	      "valid 4.0 dependent E-AC-3 frame with chanmap 0x1A00 rejected");
	CHECK(steamos_eac3_validate_dependent_frame(
		      dependent, sizeof(dependent), 0x0058) < 0,
	      "API-side 0x0058 accepted as the transmitted dependent chanmap");
	CHECK(steamos_eac3_validate_dependent_frame(
		      dependent, sizeof(dependent), 0x10000) < 0,
	      "out-of-range expected dependent chanmap accepted");
	CHECK(steamos_eac3_validate_dependent_frame(
		      NULL, sizeof(dependent), TEST_71_CHANMAP) < 0,
	      "NULL dependent frame accepted");
	CHECK(steamos_eac3_validate_dependent_frame(
		      dependent, 9, TEST_71_CHANMAP) < 0,
	      "short dependent frame accepted");
	CHECK(steamos_eac3_validate_dependent_frame(
		      dependent, sizeof(dependent) - 1, TEST_71_CHANMAP) < 0,
	      "odd or truncated dependent frame accepted");

#define CHECK_DEPENDENT_MUTATION(bit, count, value, message)            \
	do {                                                              \
		memcpy(changed, dependent, sizeof(changed));                 \
		set_bits(changed, (bit), (count), (value));                   \
		CHECK(steamos_eac3_validate_dependent_frame(                  \
			      changed, sizeof(changed), TEST_71_CHANMAP) < 0,   \
		      (message));                                             \
	} while (0)

	CHECK_DEPENDENT_MUTATION(0, 16, 0x7777,
				 "bad dependent syncword accepted");
	CHECK_DEPENDENT_MUTATION(16, 2, 0,
				 "independent strmtyp accepted as dependent");
	CHECK_DEPENDENT_MUTATION(18, 3, 1,
				 "nonzero dependent substream ID accepted");
	CHECK_DEPENDENT_MUTATION(21, 11, TEST_71_DEPENDENT_BYTES / 2U - 2U,
				 "dependent declared-size mismatch accepted");
	CHECK_DEPENDENT_MUTATION(32, 2, 1,
				 "non-48-kHz dependent frame accepted");
	CHECK_DEPENDENT_MUTATION(34, 2, 2,
				 "non-six-block dependent frame accepted");
	CHECK_DEPENDENT_MUTATION(36, 3, 7,
				 "non-4.0 dependent acmod accepted");
	CHECK_DEPENDENT_MUTATION(39, 1, 1,
				 "dependent LFE channel accepted");
	CHECK_DEPENDENT_MUTATION(40, 5, 10,
				 "AC-3 bsid accepted for dependent E-AC-3");
	CHECK_DEPENDENT_MUTATION(50, 1, 0,
				 "final dependent frame without compre accepted");
	CHECK_DEPENDENT_MUTATION(59, 1, 0,
				 "dependent frame without chanmape accepted");
	CHECK_DEPENDENT_MUTATION(60, 16, 0x0058,
				 "wrong transmitted dependent chanmap accepted");
#undef CHECK_DEPENDENT_MUTATION

	CHECK(steamos_eac3_validate_71_presentation(
		      presentation, sizeof(presentation)) == 0,
	      "valid independent-then-dependent DD+ 7.1 presentation rejected");
	CHECK(steamos_eac3_validate_71_presentation(
		      NULL, sizeof(presentation)) < 0,
	      "NULL DD+ 7.1 presentation accepted");
	CHECK(steamos_eac3_validate_71_presentation(
		      presentation, sizeof(presentation) - 1) < 0,
	      "missing dependent presentation byte accepted");

	memcpy(reordered, dependent, sizeof(dependent));
	memcpy(reordered + sizeof(dependent), base, sizeof(base));
	CHECK(steamos_eac3_validate_71_presentation(
		      reordered, sizeof(reordered)) < 0,
	      "dependent-before-independent presentation accepted");

	memcpy(reordered, presentation, sizeof(reordered));
	set_bits(reordered, 36, 3, 6);
	CHECK(steamos_eac3_validate_71_presentation(
		      reordered, sizeof(reordered)) < 0,
	      "independent base without 5.1 acmod accepted");

	memcpy(reordered, presentation, sizeof(reordered));
	set_bits(reordered + TEST_71_BASE_BYTES, 60, 16, 0x0058);
	CHECK(steamos_eac3_validate_71_presentation(
		      reordered, sizeof(reordered)) < 0,
	      "paired presentation with wrong 0x0058 chanmap accepted");
}

static void test_downmix_and_routing(void)
{
	int16_t src[8];
	int16_t independent[6];
	int16_t dependent[4];
	int16_t expected_independent[6];
	int16_t expected_dependent[4];
	int16_t impulse = 10000;
	unsigned int source;
	float mixed;

	CHECK(steamos_eac3_downmix_s16(0, 0) == 0,
	      "S16 zero downmix is nonzero");
	CHECK(steamos_eac3_downmix_s16(10000, 0) == 7071,
	      "S16 minus-3-dB coefficient or rounding is wrong");
	CHECK(steamos_eac3_downmix_s16(-10000, 0) == -7071,
	      "negative S16 minus-3-dB rounding is wrong");
	CHECK(steamos_eac3_downmix_s16(INT16_MAX, INT16_MAX) == INT16_MAX,
	      "positive S16 downmix did not saturate");
	CHECK(steamos_eac3_downmix_s16(INT16_MIN, INT16_MIN) == INT16_MIN,
	      "negative S16 downmix did not saturate");

	CHECK(steamos_eac3_downmix_s32(0, 0) == 0,
	      "S32 zero downmix is nonzero");
	CHECK(steamos_eac3_downmix_s32(1000000, 0) >= 707105 &&
	      steamos_eac3_downmix_s32(1000000, 0) <= 707108,
	      "S32 minus-3-dB coefficient or rounding is wrong");
	CHECK(steamos_eac3_downmix_s32(INT32_MAX, INT32_MAX) == INT32_MAX,
	      "positive S32 downmix did not saturate");
	CHECK(steamos_eac3_downmix_s32(INT32_MIN, INT32_MIN) == INT32_MIN,
	      "negative S32 downmix did not saturate");

	mixed = steamos_eac3_downmix_float(0.5f, 0.0f);
	CHECK(mixed > 0.353552f && mixed < 0.353554f,
	      "float minus-3-dB coefficient is wrong");
	CHECK(steamos_eac3_downmix_float(1.0f, 1.0f) == 1.0f,
	      "positive float downmix did not saturate");
	CHECK(steamos_eac3_downmix_float(-1.0f, -1.0f) == -1.0f,
	      "negative float downmix did not saturate");
	CHECK(steamos_eac3_downmix_float(NAN, 0.0f) == 0.0f,
	      "NaN float downmix did not fail closed to silence");
	CHECK(steamos_eac3_downmix_float(INFINITY, 0.0f) == 1.0f,
	      "positive-infinity float downmix did not saturate");
	CHECK(steamos_eac3_downmix_float(-INFINITY, 0.0f) == -1.0f,
	      "negative-infinity float downmix did not saturate");

	for (source = 0; source < 8; ++source) {
		memset(src, 0, sizeof(src));
		memset(expected_independent, 0, sizeof(expected_independent));
		memset(expected_dependent, 0, sizeof(expected_dependent));
		src[source] = impulse;
		switch (source) {
		case 0: expected_independent[0] = impulse; break; /* FL */
		case 1: expected_independent[1] = impulse; break; /* FR */
		case 2: /* RL */
			expected_independent[4] =
				steamos_eac3_downmix_s16(0, impulse);
			expected_dependent[2] = impulse;
			break;
		case 3: /* RR */
			expected_independent[5] =
				steamos_eac3_downmix_s16(0, impulse);
			expected_dependent[3] = impulse;
			break;
		case 4: expected_independent[2] = impulse; break; /* FC */
		case 5: expected_independent[3] = impulse; break; /* LFE */
		case 6: /* SL */
			expected_independent[4] =
				steamos_eac3_downmix_s16(impulse, 0);
			expected_dependent[0] = impulse;
			break;
		case 7: /* SR */
			expected_independent[5] =
				steamos_eac3_downmix_s16(impulse, 0);
			expected_dependent[1] = impulse;
			break;
		}
		memset(independent, 0x55, sizeof(independent));
		memset(dependent, 0x55, sizeof(dependent));
		steamos_eac3_route_71_s16(src, independent, dependent);
		CHECK(memcmp(independent, expected_independent,
			     sizeof(independent)) == 0,
		      "8-channel impulse reached wrong independent channel");
		CHECK(memcmp(dependent, expected_dependent,
			     sizeof(dependent)) == 0,
		      "8-channel impulse reached wrong dependent channel");
	}
}

static void test_burst_packing(void)
{
	uint8_t frame[TEST_FRAME_BYTES];
	uint8_t burst[STEAMOS_EAC3_BURST_BYTES];
	uint8_t tiny_payload[] = { 0x0b, 0x77, 0x12, 0x34 };
	uint8_t odd_payload[] = { 0x0b, 0x77, 0xa5 };
	size_t i;

	make_valid_frame(frame);
	memset(burst, 0xa5, sizeof(burst));
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst), frame, sizeof(frame)) == 0,
	      "valid E-AC-3 payload failed to pack");
	CHECK(memcmp(burst, "\x72\xf8\x1f\x4e\x15\x00\x80\x00", 8) == 0,
	      "E-AC-3 preamble, data type, or byte-count Pd is wrong");
	CHECK(burst[8] == frame[1] && burst[9] == frame[0],
	      "first E-AC-3 payload word was not swapped for S16_LE");
	CHECK(burst[10] == frame[3] && burst[11] == frame[2],
	      "second E-AC-3 payload word was not swapped for S16_LE");
	for (i = 8 + sizeof(frame); i < sizeof(burst); ++i)
		CHECK(burst[i] == 0, "IEC 61937 burst padding is not all zero");

	memset(burst, 0, sizeof(burst));
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst), tiny_payload,
		      sizeof(tiny_payload)) == 0,
	      "small framing vector failed to pack");
	CHECK(memcmp(burst + 8, "\x77\x0b\x34\x12", 4) == 0,
	      "S16_LE word swap does not match FFmpeg");

	memset(burst, 0, sizeof(burst));
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst), odd_payload,
		      sizeof(odd_payload)) == 0,
	      "odd-byte framing vector failed to pack");
	CHECK(memcmp(burst + 8, "\x77\x0b\x00\xa5", 4) == 0,
	      "odd final payload byte is not MSB-aligned");

	CHECK(steamos_eac3_pack_iec61937_le(
		      NULL, sizeof(burst), frame, sizeof(frame)) < 0,
	      "NULL destination accepted");
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst) - 1, frame, sizeof(frame)) < 0,
	      "short destination accepted");
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst), NULL, sizeof(frame)) < 0,
	      "NULL payload accepted");
	CHECK(steamos_eac3_pack_iec61937_le(
		      burst, sizeof(burst), frame, 0) < 0,
	      "empty payload accepted");
}

static void test_timing_and_eld(void)
{
	/* Captured read-only from target .17, card0 PCM 3 on 2026-08-01. */
	static const uint8_t target_eld[] = {
		0x10, 0x00, 0x0c, 0x00, 0x6b, 0x62, 0x00, 0x4f,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x1e, 0x6d, 0xcd, 0x81, 0x4c, 0x47, 0x20, 0x54,
		0x56, 0x20, 0x53, 0x53, 0x43, 0x52, 0x32, 0x0f,
		0x07, 0x07, 0x57, 0x07, 0x03, 0x15, 0x07, 0x50,
		0x3d, 0x1e, 0xc0, 0x5f, 0x7e, 0x07, 0x67, 0x7e,
		0x03, 0x00, 0x00, 0x00,
	};
	/* Captured read-only after reboot from target .31 on 2026-08-01. */
	static const uint8_t zero_speaker_eld[] = {
		0x10, 0x00, 0x0a, 0x00, 0x6b, 0x42, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x1e, 0x6d, 0xc8, 0xc0, 0x4c, 0x47, 0x20, 0x54,
		0x56, 0x20, 0x53, 0x53, 0x43, 0x52, 0x32, 0x0f,
		0x07, 0x07, 0x57, 0x07, 0x03, 0x15, 0x07, 0x50,
		0x67, 0x7e, 0x03, 0x00,
	};
	uint8_t changed[sizeof(target_eld)];
	size_t split_frames = 0;
	size_t carrier_threshold = 0;

	CHECK(steamos_eac3_input_frames_for_carrier_ceil(0) == 0,
	      "zero carrier frames did not map to zero input frames");
	CHECK(steamos_eac3_input_frames_for_carrier_ceil(6144) == 1536,
	      "one E-AC-3 carrier burst did not map to 1536 input frames");
	CHECK(steamos_eac3_input_frames_for_carrier_ceil(6143) == 1536,
	      "partial carrier delay was rounded down");
	CHECK(steamos_eac3_input_frames_for_carrier_ceil(6145) == 1537,
	      "carrier delay ceiling is incorrect");
	CHECK(steamos_eac3_input_frames_for_carrier_parts_ceil(
		      6141, 3, &split_frames) == 0 &&
	      split_frames == 1536,
	      "split carrier fragments were rounded separately");
	CHECK(steamos_eac3_input_frames_for_carrier_parts_ceil(
		      6142, 3, &split_frames) == 0 &&
	      split_frames == 1537,
	      "split carrier total ceiling is incorrect");
	CHECK(steamos_eac3_input_frames_for_carrier_parts_ceil(
		      SIZE_MAX, 1, &split_frames) == -EOVERFLOW,
	      "split carrier overflow was accepted");
	CHECK(steamos_eac3_input_frames_for_carrier_parts_ceil(
		      1, 1, NULL) == -EINVAL,
	      "NULL split carrier result was accepted");
	CHECK(steamos_eac3_scale_start_threshold(
		      1536, 16384, 65536, &carrier_threshold) == 0 &&
	      carrier_threshold == 6144,
	      "ordinary ALSA start threshold was not scaled by four");
	CHECK(steamos_eac3_scale_start_threshold(
		      (size_t)LONG_MAX, 16384, 65536,
		      &carrier_threshold) == 0 &&
	      carrier_threshold == 65536,
	      "PipeWire LONG_MAX manual-start sentinel was not preserved");
	CHECK(steamos_eac3_scale_start_threshold(
		      SIZE_MAX, 16384, 65536, &carrier_threshold) == 0 &&
	      carrier_threshold == 65536,
	      "maximum-size manual-start sentinel was multiplied");
	CHECK(steamos_eac3_scale_start_threshold(
		      16384, 16384, 65536, &carrier_threshold) == 0 &&
	      carrier_threshold == 65536,
	      "logical boundary did not map to carrier boundary");
	CHECK(steamos_eac3_scale_start_threshold(
		      4097, SIZE_MAX, 16384, &carrier_threshold) == -EOVERFLOW,
	      "non-sentinel start-threshold overflow was accepted");
	CHECK(steamos_eac3_scale_start_threshold(
		      1, 0, 16384, &carrier_threshold) == -EINVAL,
	      "zero logical boundary was accepted");
	CHECK(steamos_eac3_scale_start_threshold(
		      1, 16384, 16384, NULL) == -EINVAL,
	      "NULL carrier threshold result was accepted");

	CHECK(steamos_eac3_eld_supports(target_eld, sizeof(target_eld),
				       6, 48000) == 1,
	      "target ELD did not advertise E-AC-3 5.1 at 48 kHz");
	CHECK(steamos_eac3_eld_supports(target_eld, sizeof(target_eld),
				       8, 48000) == 1,
	      "target ELD did not advertise the confirmed DD+ 7.1 speaker set");
	CHECK(steamos_eac3_eld_supports(zero_speaker_eld,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 1,
	      "current ELD with Linux zero-speaker fallback rejected DD+ 7.1");
	CHECK(steamos_eac3_eld_supports(zero_speaker_eld,
				       sizeof(zero_speaker_eld),
				       8, 96000) == 0,
	      "current ELD incorrectly advertised DD+ 7.1 at 96 kHz");
	CHECK(steamos_eac3_eld_supports(target_eld, sizeof(target_eld),
				       9, 48000) == 0,
	      "target ELD incorrectly accepted nine E-AC-3 channels");
	CHECK(steamos_eac3_eld_supports(target_eld, sizeof(target_eld),
				       6, 96000) == 0,
	      "target ELD incorrectly accepted E-AC-3 at 96 kHz");
	CHECK(steamos_eac3_eld_supports(target_eld, 33, 6, 48000) == 0,
	      "truncated ELD SAD table was accepted");

	memcpy(changed, target_eld, sizeof(changed));
	changed[7] &= ~(1U << 6); /* remove RLC/RRC speaker allocation */
	CHECK(steamos_eac3_eld_supports(changed, sizeof(changed),
				       8, 48000) == 0,
	      "8-channel gate accepted ELD without rear-center L/R speakers");

	memcpy(changed, target_eld, sizeof(changed));
	changed[7] = 0; /* Linux treats unavailable allocation as unconstrained. */
	CHECK(steamos_eac3_eld_supports(changed, sizeof(changed),
				       8, 48000) == 1,
	      "zero speaker allocation with an eight-channel E-AC-3 SAD rejected");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[34] = (10U << 3) | 5U; /* E-AC-3, six channels. */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "zero-allocation fallback accepted a six-channel E-AC-3 SAD");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[35] &= ~(1U << 2); /* remove 48 kHz from E-AC-3 SAD */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "zero-allocation fallback accepted E-AC-3 without 48 kHz");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[7] = (1U << 3) | (1U << 6);
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 1,
	      "minimal explicit 0x48 speaker allocation rejected");
	changed[7] = 1U << 3;
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "explicit 0x08 allocation without RLC/RRC accepted");
	changed[7] = 1U << 6;
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "explicit 0x40 allocation without RL/RR accepted");
	changed[7] = 1U << 7; /* reserved bit; defined allocation remains zero */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 1,
	      "reserved speaker bit was mistaken for an explicit allocation");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[34] = 0x0f; /* turn the only E-AC-3 SAD into LPCM */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "zero-allocation fallback accepted ELD without E-AC-3");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[5] &= 0x0fU; /* no SADs */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "zero speaker allocation and zero SAD count accepted");

	CHECK(steamos_eac3_eld_supports(zero_speaker_eld,
				       sizeof(zero_speaker_eld) - 1U,
				       8, 48000) == 0,
	      "truncated current ELD accepted");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[2] = 11; /* declared 48 bytes, supplied buffer has 44 */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "ELD baseline length beyond supplied buffer accepted");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[0] = 0; /* reserved/unknown ELD version */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "invalid ELD version accepted");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[4] = (changed[4] & 0xe0U) | 17U;
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "reserved monitor-name length accepted");

	memcpy(changed, zero_speaker_eld, sizeof(zero_speaker_eld));
	changed[2] = 9; /* declared baseline ends inside the SAD table */
	CHECK(steamos_eac3_eld_supports(changed,
				       sizeof(zero_speaker_eld),
				       8, 48000) == 0,
	      "SAD table beyond declared baseline length accepted");

	memcpy(changed, target_eld, sizeof(changed));
	changed[34] = 0x0f; /* turn the E-AC-3 SAD into LPCM */
	CHECK(steamos_eac3_eld_supports(changed, sizeof(changed),
				       6, 48000) == 0,
	      "ELD without an E-AC-3 SAD was accepted");
}

static int pack_stdin_to_stdout(void)
{
	uint8_t frame[STEAMOS_EAC3_BURST_BYTES];
	uint8_t burst[STEAMOS_EAC3_BURST_BYTES];
	size_t filled = 0;
	size_t count;
	int err;

	while ((count = fread(frame + filled, 1, sizeof(frame) - filled, stdin)) > 0)
		filled += count;
	if (ferror(stdin)) {
		perror("read");
		return 2;
	}
	if (filled == sizeof(frame) && fgetc(stdin) != EOF) {
		fprintf(stderr, "input exceeds one E-AC-3 burst\n");
		return 2;
	}

	err = steamos_eac3_validate_frame(frame, filled);
	if (err < 0) {
		fprintf(stderr, "invalid E-AC-3 frame: %d\n", err);
		return 2;
	}
	err = steamos_eac3_pack_iec61937_le(
		burst, sizeof(burst), frame, filled);
	if (err < 0) {
		fprintf(stderr, "could not pack E-AC-3 frame: %d\n", err);
		return 2;
	}
	if (fwrite(burst, 1, sizeof(burst), stdout) != sizeof(burst)) {
		perror("write");
		return 2;
	}
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 2 && strcmp(argv[1], "pack") == 0)
		return pack_stdin_to_stdout();
	if (argc != 1) {
		fprintf(stderr, "usage: %s [pack]\n", argv[0]);
		return 2;
	}

	test_frame_validation();
	test_dependent_and_pair_validation();
	test_downmix_and_routing();
	test_burst_packing();
	test_timing_and_eld();
	if (failures) {
		fprintf(stderr, "%d C framing contract test(s) failed\n", failures);
		return 1;
	}
	puts("C E-AC-3 framing contract tests passed.");
	return 0;
}
