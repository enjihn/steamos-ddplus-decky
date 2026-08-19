/* Offline contract checks for the production 7.1 routing/framing seams. */

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "pcm_eac3_test.h"

#define INDEPENDENT_BYTES 3072U
#define DEPENDENT_BYTES   2048U
#define PRESENTATION_BYTES (INDEPENDENT_BYTES + DEPENDENT_BYTES)

static int failures;

#define CHECK(condition, message) do { \
	if (!(condition)) { \
		fprintf(stderr, "FAIL: %s\n", message); \
		failures++; \
	} \
} while (0)

static void put_bits(uint8_t *dst, size_t *position, unsigned int count,
		     unsigned int value)
{
	unsigned int i;

	for (i = 0; i < count; ++i) {
		unsigned int bit = (value >> (count - i - 1)) & 1U;
		size_t pos = (*position)++;

		dst[pos / 8] |= bit << (7 - (pos % 8));
	}
}

static void make_frame(uint8_t *dst, size_t bytes, int dependent)
{
	size_t pos = 0;

	memset(dst, 0, bytes);
	put_bits(dst, &pos, 16, 0x0b77);
	put_bits(dst, &pos, 2, dependent ? 1 : 0);
	put_bits(dst, &pos, 3, 0);
	put_bits(dst, &pos, 11, bytes / 2U - 1U);
	put_bits(dst, &pos, 2, 0); /* 48 kHz */
	put_bits(dst, &pos, 2, 3); /* six blocks */
	put_bits(dst, &pos, 3, dependent ? 6 : 7); /* quad or 3/2 */
	put_bits(dst, &pos, 1, dependent ? 0 : 1); /* no dependent LFE */
	put_bits(dst, &pos, 5, 16);
	put_bits(dst, &pos, 5, 31); /* dialnorm */
	put_bits(dst, &pos, 1, dependent ? 1 : 0); /* compre */
	if (dependent) {
		put_bits(dst, &pos, 8, 0); /* compr */
		put_bits(dst, &pos, 1, 1); /* chanmape */
		put_bits(dst, &pos, 16, 0x1a00);
	}
}

static void test_routing(void)
{
	const int16_t src[8] = { 100, 200, 300, 400, 500, 600, 700, 800 };
	int16_t independent[6];
	int16_t dependent[4];

	steamos_eac3_route_71_s16(src, independent, dependent);
	CHECK(independent[0] == 100 && independent[1] == 200,
	      "front channels changed");
	CHECK(independent[2] == 500 && independent[3] == 600,
	      "center or LFE channel changed");
	CHECK(independent[4] == steamos_eac3_downmix_s16(700, 300) &&
	      independent[5] == steamos_eac3_downmix_s16(800, 400),
	      "surround downmix is incorrect");
	CHECK(dependent[0] == 700 && dependent[1] == 800 &&
	      dependent[2] == 300 && dependent[3] == 400,
	      "dependent Ls,Rs,Lrs,Rrs order is incorrect");
	CHECK(steamos_eac3_downmix_s16(INT16_MAX, INT16_MAX) == INT16_MAX,
	      "positive S16 downmix did not saturate");
	CHECK(steamos_eac3_downmix_s16(INT16_MIN, INT16_MIN) == INT16_MIN,
	      "negative S16 downmix did not saturate");
	CHECK(steamos_eac3_downmix_s32(INT32_MAX, INT32_MAX) == INT32_MAX,
	      "positive S32 downmix did not saturate");
	CHECK(steamos_eac3_downmix_float(1.0f, 1.0f) == 1.0f,
	      "positive float downmix did not saturate");
}

static void test_presentation(void)
{
	uint8_t presentation[PRESENTATION_BYTES];
	uint8_t changed[PRESENTATION_BYTES];

	make_frame(presentation, INDEPENDENT_BYTES, 0);
	make_frame(presentation + INDEPENDENT_BYTES, DEPENDENT_BYTES, 1);
	CHECK(steamos_eac3_validate_71_presentation(
		      presentation, sizeof(presentation)) == 0,
	      "valid paired presentation rejected");
	CHECK(steamos_eac3_validate_dependent_frame(
		      presentation + INDEPENDENT_BYTES, DEPENDENT_BYTES,
		      0x1a00) == 0,
	      "valid dependent frame rejected");

	memcpy(changed, presentation, sizeof(changed));
	changed[INDEPENDENT_BYTES + 7] ^= 0x01; /* corrupt chanmap */
	CHECK(steamos_eac3_validate_71_presentation(
		      changed, sizeof(changed)) < 0,
	      "wrong dependent chanmap accepted");
	CHECK(steamos_eac3_validate_71_presentation(
		      presentation, sizeof(presentation) - 2) < 0,
	      "partial paired presentation accepted");
}

static void test_eld_gate(void)
{
	uint8_t eld[24] = { 0 };

	eld[0] = 2U << 3; /* CEA-861D ELD version */
	eld[2] = 5U; /* four-byte header plus five baseline dwords */
	eld[5] = 1U << 4; /* one SAD */
	eld[7] = (1U << 3) | (1U << 6); /* RL/RR and RLC/RRC */
	eld[20] = (10U << 3) | 7U; /* E-AC-3, eight channels */
	eld[21] = 1U << 2; /* 48 kHz */
	CHECK(steamos_eac3_eld_supports(eld, sizeof(eld), 8, 48000) == 1,
	      "valid eight-channel ELD rejected");
	eld[7] = 0; /* Linux fallback when allocation is unavailable. */
	CHECK(steamos_eac3_eld_supports(eld, sizeof(eld), 8, 48000) == 1,
	      "zero speaker allocation with an eight-channel E-AC-3 SAD rejected");
	eld[7] = 1U << 3;
	CHECK(steamos_eac3_eld_supports(eld, sizeof(eld), 8, 48000) == 0,
	      "eight-channel ELD without RLC/RRC accepted");
	eld[7] = 1U << 6;
	CHECK(steamos_eac3_eld_supports(eld, sizeof(eld), 8, 48000) == 0,
	      "eight-channel ELD without RL/RR accepted");
}

int main(void)
{
	test_routing();
	test_presentation();
	test_eld_gate();
	if (failures)
		return 1;
	puts("pcm_eac3 7.1 self-test passed");
	return 0;
}
