// sdram_fft_s2s.c -- the FFT through the DMA, samples and results in SDRAM (sdram_fft_body.h); vector set random, N = 256
#define SDRAM_TEST "sdram_fft_s2s"
#define SDRAM_X 1
#define SDRAM_Y 1
#include "soc.h"
#include "vec_random_n256.h"
#include "sdram_fft_body.h"
