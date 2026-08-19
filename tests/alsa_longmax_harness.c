/*
 * Safe target-side regression harness for PipeWire's ALSA sw-params contract.
 *
 * The caller supplies the complete outer plug PCM string and should use
 * steamos_eac3 with a "null" slave. The production plugin still validates the
 * live HDMI ELD, but the null slave never opens or changes the HDMI device.
 */

#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include <alsa/asoundlib.h>

#define CHANNELS 6U
#define RATE 48000U
#define PERIOD_FRAMES 1536U
#define BUFFER_FRAMES 6144U

static int fail_alsa(const char *operation, int error)
{
	fprintf(stderr, "%s: %s\n", operation, snd_strerror(error));
	return 1;
}

int main(int argc, char **argv)
{
	snd_pcm_t *pcm = NULL;
	snd_pcm_hw_params_t *hw;
	snd_pcm_sw_params_t *sw;
	snd_pcm_uframes_t period = PERIOD_FRAMES;
	snd_pcm_uframes_t buffer = BUFFER_FRAMES;
	snd_pcm_uframes_t boundary;
	unsigned int rate = RATE;
	unsigned int channels = CHANNELS;
	int32_t *silence = NULL;
	snd_pcm_sframes_t result;
	snd_pcm_uframes_t written = 0;
	int error;
	int attempts;

	if (argc != 2) {
		fprintf(stderr, "usage: %s PCM\n", argv[0]);
		return 2;
	}

	error = snd_pcm_open(&pcm, argv[1], SND_PCM_STREAM_PLAYBACK,
			     SND_PCM_NONBLOCK);
	if (error < 0)
		return fail_alsa("snd_pcm_open", error);

	snd_pcm_hw_params_alloca(&hw);
	if ((error = snd_pcm_hw_params_any(pcm, hw)) < 0 ||
	    (error = snd_pcm_hw_params_set_access(
		    pcm, hw, SND_PCM_ACCESS_RW_INTERLEAVED)) < 0 ||
	    (error = snd_pcm_hw_params_set_format(
		    pcm, hw, SND_PCM_FORMAT_S32_LE)) < 0 ||
	    (error = snd_pcm_hw_params_set_channels_near(
		    pcm, hw, &channels)) < 0 ||
	    (error = snd_pcm_hw_params_set_rate_near(
		    pcm, hw, &rate, NULL)) < 0 ||
	    (error = snd_pcm_hw_params_set_period_size_near(
		    pcm, hw, &period, NULL)) < 0 ||
	    (error = snd_pcm_hw_params_set_buffer_size_near(
		    pcm, hw, &buffer)) < 0 ||
	    (error = snd_pcm_hw_params(pcm, hw)) < 0) {
		snd_pcm_close(pcm);
		return fail_alsa("hardware parameters", error);
	}
	if (channels != CHANNELS || rate != RATE ||
	    period != PERIOD_FRAMES || buffer < PERIOD_FRAMES * 2U) {
		fprintf(stderr,
			"unexpected negotiated format: %u ch %u Hz period %lu buffer %lu\n",
			channels, rate, period, buffer);
		snd_pcm_close(pcm);
		return 1;
	}

	snd_pcm_sw_params_alloca(&sw);
	if ((error = snd_pcm_sw_params_current(pcm, sw)) < 0 ||
	    (error = snd_pcm_sw_params_get_boundary(sw, &boundary)) < 0 ||
	    (error = snd_pcm_sw_params_set_avail_min(
		    pcm, sw, PERIOD_FRAMES)) < 0 ||
	    (error = snd_pcm_sw_params_set_start_threshold(
		    pcm, sw, (snd_pcm_uframes_t)LONG_MAX)) < 0 ||
	    (error = snd_pcm_sw_params(pcm, sw)) < 0) {
		snd_pcm_close(pcm);
		return fail_alsa("LONG_MAX software parameters", error);
	}
	printf("sw_params_ok boundary=%lu start_threshold=%ld\n",
	       boundary, LONG_MAX);

	if ((error = snd_pcm_prepare(pcm)) < 0) {
		snd_pcm_close(pcm);
		return fail_alsa("snd_pcm_prepare", error);
	}

	silence = calloc(PERIOD_FRAMES * CHANNELS, sizeof(*silence));
	if (!silence) {
		snd_pcm_close(pcm);
		fputs("could not allocate silence buffer\n", stderr);
		return 1;
	}

	for (attempts = 0;
	     written < PERIOD_FRAMES && attempts < 20;
	     ++attempts) {
		result = snd_pcm_writei(
			pcm, silence + written * CHANNELS,
			PERIOD_FRAMES - written);
		if (result == -EAGAIN) {
			error = snd_pcm_wait(pcm, 100);
			if (error < 0) {
				free(silence);
				snd_pcm_close(pcm);
				return fail_alsa("snd_pcm_wait before start", error);
			}
			continue;
		}
		if (result < 0) {
			free(silence);
			snd_pcm_close(pcm);
			return fail_alsa("snd_pcm_writei", (int)result);
		}
		if (result == 0) {
			free(silence);
			snd_pcm_close(pcm);
			fputs("snd_pcm_writei made no progress\n", stderr);
			return 1;
		}
		written += (snd_pcm_uframes_t)result;
	}
	if (written < PERIOD_FRAMES) {
		free(silence);
		snd_pcm_close(pcm);
		fputs("snd_pcm_writei timed out before one encoder frame\n",
		      stderr);
		return 1;
	}

	if ((error = snd_pcm_start(pcm)) < 0) {
		free(silence);
		snd_pcm_close(pcm);
		return fail_alsa("snd_pcm_start", error);
	}
	puts("start_ok");

	for (attempts = 0; attempts < 20; ++attempts) {
		error = snd_pcm_drain(pcm);
		if (error != -EAGAIN)
			break;
		snd_pcm_wait(pcm, 100);
	}
	if (error < 0) {
		free(silence);
		snd_pcm_close(pcm);
		return fail_alsa("snd_pcm_drain", error);
	}

	free(silence);
	if ((error = snd_pcm_close(pcm)) < 0)
		return fail_alsa("snd_pcm_close", error);
	puts("longmax_null_harness_ok");
	return 0;
}
