// sdram_fft_r2s.c -- the FFT through the DMA, samples from the data RAM, results to SDRAM (sdram_fft_body.h); vector set random, N = 256
#define SDRAM_TEST "sdram_fft_r2s"
#define SDRAM_X 0
#define SDRAM_Y 1
#include "soc.h"
#include "vec_random_n256.h"
#include "sdram_fft_body.h"
