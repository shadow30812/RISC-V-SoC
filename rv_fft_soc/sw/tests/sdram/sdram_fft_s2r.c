// sdram_fft_s2r.c -- the FFT through the DMA, samples from SDRAM, results to the data RAM (sdram_fft_body.h); vector set random, N = 256
#define SDRAM_TEST "sdram_fft_s2r"
#define SDRAM_X 1
#define SDRAM_Y 0
#include "soc.h"
#include "vec_random_n256.h"
#include "sdram_fft_body.h"
