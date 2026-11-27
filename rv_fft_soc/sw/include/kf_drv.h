// kf_drv.h -- driver for kf_accel in the v2.1 SoC (SOC_CORE=v2m_kf; docs/kf_integration.md section 4).
//
// kf_top's registers at 0x8008_0000 (deps/kf_accel/docs/architecture.md section 6), its TX port
// (u, z words in) at 0x8008_4000 and RX port (x words out) at 0x8008_4010, each behind a 16-word FIFO,
// and the simulation-only plant at 0x8009_0000. Header-only: every program that includes it gets the
// static functions it uses.
#ifndef KF_DRV_H
#define KF_DRV_H

#include "soc.h"

#define KF_BASE          0x80080000u
#define KF_CONTROL       REG32(KF_BASE + 0x000)
#define KF_STATUS        REG32(KF_BASE + 0x004)
#define KF_CONFIG_REG    REG32(KF_BASE + 0x008)
#define KF_VERSION       REG32(KF_BASE + 0x00C)
#define KF_STEP_COUNT    REG32(KF_BASE + 0x010)
#define KF_SAT_COUNT     REG32(KF_BASE + 0x014)
#define KF_CYCLES_LAST   REG32(KF_BASE + 0x018)
#define KF_OUT_EXP_REG   REG32(KF_BASE + 0x01C)
#define KF_DIV_CAUSE     REG32(KF_BASE + 0x020)
#define KF_HOST(word)    REG32(KF_BASE + 4u * (uint32_t)(word))      // DESC / EXP / UCODE / MAT by word offset
#define KF_MAT(id, i, k) KF_HOST(0x800u + 64u * (id) + 8u * (i) + (k))
#define KF_EXP(id)       KF_HOST(0x60u + (id))

#define KF_CTL_STEP      (1u << 0)
#define KF_CTL_IRQ_EN    (1u << 2)
#define KF_CTL_BATCH     (1u << 3)
#define KF_ST_BUSY       (1u << 0)
#define KF_ST_DONE       (1u << 1)
#define KF_ST_SAT        (1u << 2)
#define KF_ST_DIVERGED   (1u << 3)
#define KF_ST_BAD_PROG   (1u << 4)
#define KF_ST_BAD_INPUT  (1u << 5)
#define KF_ST_ERRORS     (KF_ST_DIVERGED | KF_ST_BAD_PROG | KF_ST_BAD_INPUT)

#define KF_TX_DATA       REG32(0x80084000u)
#define KF_TX_DATA_LAST  REG32(0x80084004u)
#define KF_TX_STATUS     REG32(0x80084008u)
#define KF_RX_DATA       REG32(0x80084010u)
#define KF_RX_STATUS     REG32(0x80084014u)

#define INTC_SRC_KF      4u
#define DMA_MODE_TARGET_KF (1u << 2)    // v2.1: the DMA's streams go to kf_accel, not the FFT

#define PLANT_BASE       0x80090000u
#define PLANT_CONTROL    REG32(PLANT_BASE + 0x00)
#define PLANT_STEPS      REG32(PLANT_BASE + 0x04)
#define PLANT_Z0         REG32(PLANT_BASE + 0x08)
#define PLANT_Z1         REG32(PLANT_BASE + 0x0C)
#define PLANT_U          REG32(PLANT_BASE + 0x10)
#define PLANT_STATUS     REG32(PLANT_BASE + 0x14)

// the program image of a generated header (sw/gen_kf.py): every host write before the first step
static inline void kf_load(const uint16_t *addr, const uint32_t *data, int n) {
  for (int i = 0; i < n; i++) KF_HOST(addr[i]) = data[i];
}

// one step's inputs (u then z0 ... z_{m-1}); the last word carries TLAST
static inline void kf_push(const int32_t *w, int n) {
  for (int i = 0; i < n - 1; i++) KF_TX_DATA = (uint32_t)w[i];
  KF_TX_DATA_LAST = (uint32_t)w[n - 1];
}

// the estimate words of one step (blocking pops: each waits for its word)
static inline void kf_pop(int32_t *x, int n) {
  for (int i = 0; i < n; i++) x[i] = (int32_t)KF_RX_DATA;
}

// start a step and spin on DONE; returns STATUS (DONE cleared)
static inline uint32_t kf_step_poll(void) {
  KF_CONTROL = KF_CTL_STEP;
  uint32_t st;
  do {
    st = KF_STATUS;
  } while (!(st & KF_ST_DONE));
  KF_STATUS = KF_ST_DONE;
  return st;
}

// a / 2^sh rounded half to even (sh >= 1): the LQR's final shift (gen_kf.py rne_shift)
static inline int64_t kf_rne64(int64_t a, int sh) {
  int64_t q = a >> sh;
  int64_t rem = a - (q << sh);
  int64_t half = (int64_t)1 << (sh - 1);
  return q + ((rem > half || (rem == half && (q & 1))) ? 1 : 0);
}

// u = -K x in the u format, clamped (docs/kf_integration.md section 6.1)
static inline int32_t kf_lqr(const int32_t *K_q, const int32_t *x, int n, int shift, int32_t umax) {
  int64_t acc = 0;
  for (int j = 0; j < n; j++) acc += (int64_t)K_q[j] * x[j];
  int64_t u = -kf_rne64(acc, shift);
  if (u > umax) u = umax;
  if (u < -umax) u = -umax;
  return (int32_t)u;
}

#endif
