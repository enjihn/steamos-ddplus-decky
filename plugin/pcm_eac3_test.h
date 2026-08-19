#ifndef STEAMOS_PCM_EAC3_TEST_H
#define STEAMOS_PCM_EAC3_TEST_H

#include <stddef.h>
#include <stdint.h>

#define STEAMOS_EAC3_BURST_BYTES 24576U

int steamos_eac3_validate_frame(const uint8_t *payload, size_t payload_bytes);
int steamos_eac3_validate_dependent_frame(const uint8_t *payload,
					   size_t payload_bytes,
					   unsigned int expected_chanmap);
int steamos_eac3_validate_71_presentation(const uint8_t *payload,
					  size_t payload_bytes);
int16_t steamos_eac3_downmix_s16(int16_t side, int16_t rear);
int32_t steamos_eac3_downmix_s32(int32_t side, int32_t rear);
float steamos_eac3_downmix_float(float side, float rear);
void steamos_eac3_route_71_s16(const int16_t src[8], int16_t independent[6],
			       int16_t dependent[4]);
int steamos_eac3_pack_iec61937_le(uint8_t *dst, size_t dst_bytes,
					 const uint8_t *payload,
					 size_t payload_bytes);
size_t steamos_eac3_input_frames_for_carrier_ceil(size_t carrier_frames);
int steamos_eac3_input_frames_for_carrier_parts_ceil(
	size_t queued_carrier_frames, size_t unwritten_carrier_frames,
	size_t *input_frames);
int steamos_eac3_scale_start_threshold(
	size_t logical_threshold, size_t logical_boundary,
	size_t carrier_boundary, size_t *carrier_threshold);
int steamos_eac3_eld_supports(const uint8_t *eld, size_t eld_bytes,
			      unsigned int channels, unsigned int rate);

#endif
