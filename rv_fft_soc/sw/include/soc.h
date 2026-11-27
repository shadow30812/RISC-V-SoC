// soc.h -- rv_fft_soc register map (docs/memory_map.md) and runtime.
#ifndef SOC_H
#define SOC_H

#include <stddef.h>
#include <stdint.h>

#define REG32(a) (*(volatile uint32_t *)(a))

// ---- axil_spi, 0x8000_0000 (legacy layout)
#define SPI_BASE        0x80000000u
#define SPI_DATA        REG32(SPI_BASE + 0x0)
#define SPI_CTRL_STATUS REG32(SPI_BASE + 0x4)
#define SPI_ST_TX_FULL  (1u << 2)
#define SPI_ST_TX_EMPTY (1u << 3)
#define SPI_ST_BUSY     (1u << 4)

// ---- FFT control (fft_top via axil_cdc), 0x8001_0000
#define FFT_BASE        0x80010000u
#define FFT_CONTROL     REG32(FFT_BASE + 0x00)
#define FFT_STATUS      REG32(FFT_BASE + 0x04)
#define FFT_CONFIG      REG32(FFT_BASE + 0x08)
#define FFT_SCALE       REG32(FFT_BASE + 0x0C)
#define FFT_VERSION     REG32(FFT_BASE + 0x10)
#define FFT_FRAME_COUNT REG32(FFT_BASE + 0x14)
#define FFT_SAT_COUNT   REG32(FFT_BASE + 0x18)
#define FFT_PEAK_EXP    REG32(FFT_BASE + 0x1C)

// ---- sample TX port, 0x8002_0000
#define TX_BASE         0x80020000u
#define TX_DATA         REG32(TX_BASE + 0x0)
#define TX_DATA_LAST    REG32(TX_BASE + 0x4)
#define TX_STATUS       REG32(TX_BASE + 0x8)

// ---- result RX port, 0x8003_0000
#define RX_BASE         0x80030000u
#define RX_DATA         REG32(RX_BASE + 0x0)
#define RX_STATUS       REG32(RX_BASE + 0x4)
#define RX_ST_EMPTY       (1u << 16)
#define RX_ST_HEAD_LAST   (1u << 17)
#define RX_ST_LAST_POPPED (1u << 18)

// ---- axil_timer, 0x8004_0000
#define TIMER_BASE      0x80040000u
#define TIMER_CYCLE_LO  REG32(TIMER_BASE + 0x00)
#define TIMER_CYCLE_HI  REG32(TIMER_BASE + 0x04)
#define TIMER_BUS_ERR   REG32(TIMER_BASE + 0x08)
#define TIMER_ERR_ADDR  REG32(TIMER_BASE + 0x0C)
#define TIMER_ERR_COUNT REG32(TIMER_BASE + 0x10)
#define TIMER_TX_HWM    REG32(TIMER_BASE + 0x14)
#define TIMER_RX_HWM    REG32(TIMER_BASE + 0x18)
#define TIMER_TEST      REG32(TIMER_BASE + 0x1C)
#define TIMER_CONSOLE   REG32(TIMER_BASE + 0x20)
#define TIMER_VERSION   REG32(TIMER_BASE + 0x24)
#define TIMER_WDT_LIMIT REG32(TIMER_BASE + 0x28)
#define BUS_ERR_SLVERR   (1u << 0)
#define BUS_ERR_DECERR   (1u << 1)
#define BUS_ERR_WDT      (1u << 2)
#define BUS_ERR_ORPHAN   (1u << 3)
#define BUS_ERR_OVERFLOW (1u << 4)
#define BUS_ERR_WRITE    (1u << 8)

// ---- axil_clint, 0x8006_0000 (precise-mode SoC only: SOC_CORE=v2*; memory_map.md section 9)
#define CLINT_BASE        0x80060000u
#define CLINT_MSIP        REG32(CLINT_BASE + 0x0000)
#define CLINT_MTIMECMP_LO REG32(CLINT_BASE + 0x4000)
#define CLINT_MTIMECMP_HI REG32(CLINT_BASE + 0x4004)
#define CLINT_MTIME_LO    REG32(CLINT_BASE + 0xBFF8)
#define CLINT_MTIME_HI    REG32(CLINT_BASE + 0xBFFC)

// ---- v2.0 (Project 5, SOC_CORE=v2m_dma*: docs/dma_design.md): interrupt controller and DMA
#define INTC_BASE         0x80050000u
#define INTC_PENDING      REG32(INTC_BASE + 0x0)
#define INTC_ENABLE       REG32(INTC_BASE + 0x4)
#define INTC_CLAIM        REG32(INTC_BASE + 0x8)
#define INTC_RAW          REG32(INTC_BASE + 0xC)
#define INTC_SRC_MM2S     1u
#define INTC_SRC_S2MM     2u
#define INTC_SRC_DMA_ERR  3u

#define DMA_BASE          0x80070000u
#define DMA_MM2S          0x00u     // channel block offsets
#define DMA_S2MM          0x40u
#define DMA_CONTROL(c)    REG32(DMA_BASE + (c) + 0x00)
#define DMA_STATUS(c)     REG32(DMA_BASE + (c) + 0x04)
#define DMA_ADDR(c)       REG32(DMA_BASE + (c) + 0x08)
#define DMA_LENGTH(c)     REG32(DMA_BASE + (c) + 0x0C)
#define DMA_NEXT_ADDR(c)  REG32(DMA_BASE + (c) + 0x10)
#define DMA_NEXT_LEN(c)   REG32(DMA_BASE + (c) + 0x14)
#define DMA_ACTUAL(c)     REG32(DMA_BASE + (c) + 0x18)
#define DMA_ERR_ADDR(c)   REG32(DMA_BASE + (c) + 0x1C)
#define DMA_BUSY_CYCLES(c) REG32(DMA_BASE + (c) + 0x20)
#define DMA_COMPLETED(c)  REG32(DMA_BASE + (c) + 0x24)   // transfers completed since reset
#define DMA_MODE          REG32(DMA_BASE + 0x80)
#define DMA_VERSION       REG32(DMA_BASE + 0x84)
#define DMA_DROPPED       REG32(DMA_BASE + 0x88)
// CONTROL fields
#define DMA_CTL_START     (1u << 0)
#define DMA_CTL_ABORT     (1u << 1)
#define DMA_CTL_IRQ_EN    (1u << 2)
#define DMA_CTL_QUEUE     (1u << 3)
#define DMA_CTL_BL(l)     (((uint32_t)(l) & 0xFu) << 4)   // burst length 2^l beats
#define DMA_CTL_OUT(n)    ((((uint32_t)(n) - 1u) & 3u) << 8)  // MM2S outstanding bursts 1..4
// STATUS fields
#define DMA_ST_BUSY       (1u << 0)
#define DMA_ST_DONE       (1u << 1)
#define DMA_ST_ERROR      (1u << 2)
#define DMA_ST_NEXT       (1u << 3)
#define DMA_ST_RESP(s)    (((s) >> 4) & 3u)
#define DMA_ST_ABORTED    (1u << 6)
#define DMA_ST_OVERFLOW   (1u << 7)
#define DMA_ST_BADCFG     (1u << 8)
#define DMA_ST_W1C        (DMA_ST_DONE | DMA_ST_ERROR | DMA_ST_ABORTED | DMA_ST_OVERFLOW | DMA_ST_BADCFG)
#define DMA_MODE_PIO      0u
#define DMA_MODE_DMA      1u
#define DMA_MODE_ERR      (1u << 1)
#define DMA_VERSION_V200  0x00020000u

// ---- test signatures (memory_map.md section 8.1)
#define TEST_PASS 0x600DC0DEu
#define TEST_FAIL(code, index) (0xFA000000u | (((uint32_t)(code) & 0xFFu) << 16) | ((uint32_t)(index) & 0xFFFFu))
// main returns 0 for pass, or FAIL_CODE(code, index) (crt0.S turns it into TEST_FAIL)
#define FAIL_CODE(code, index) ((((int)(code) & 0xFF) << 16) | ((int)(index) & 0xFFFF))

// 64-bit cycle count: LO first (latches HI), then HI
static inline uint64_t soc_cycles(void) {
  uint32_t lo = TIMER_CYCLE_LO;
  uint32_t hi = TIMER_CYCLE_HI;
  return ((uint64_t)hi << 32) | lo;
}

void _exit(int code) __attribute__((noreturn));  // crt0.S: report main's code and stop
void soc_putc(char c);
void soc_puts(const char *s);
void soc_puthex(uint32_t v);
void soc_putdec(int32_t v);

void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);

#endif
