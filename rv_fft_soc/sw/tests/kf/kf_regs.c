// kf_regs.c -- kf_accel's registers and stream ports through the CPU (docs/kf_integration.md section 6.2).
//
// After reset: VERSION, CONFIG, STATUS, STEP_COUNT, the TX port's FREE and the RX port's EMPTY. Then
// OUT_EXP's sign extension, a matrix word through the MAT window, the TX FIFO level while words wait,
// one step (STEP_COUNT, CYCLES, the RX level, TLAST on the last x word), SAT_COUNT's write-to-clear, and
// a load from an unused offset: kf_top answers SLVERR, which the precise core turns into a load
// access fault (mcause 5, mtval = the address); the handler skips the load.
#define KF_TEST "kf_regs"
#include "kf_common.h"

static volatile uint32_t faults, fault_cause, fault_addr;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  faults++;
  fault_cause = mcause;
  fault_addr = mtval;
  return mepc + 4;                       // RV32IM: every instruction is 4 bytes
}

int main(void) {
  if (KF_VERSION != KF_VERSION_V100) FAIL_AT(1, KF_VERSION);
  if (KF_CONFIG_REG != KF_CONFIG) FAIL_AT(2, KF_CONFIG_REG);
  if (KF_STATUS != 0) FAIL_AT(3, KF_STATUS);
  if (KF_STEP_COUNT != 0) FAIL_AT(4, KF_STEP_COUNT);
  if ((KF_TX_STATUS & 0x1FFFFu) != 16u) FAIL_AT(5, KF_TX_STATUS);
  if (!(KF_RX_STATUS & RX_ST_EMPTY)) FAIL_AT(6, KF_RX_STATUS);
  KF_OUT_EXP_REG = (uint32_t)-15;
  if (KF_OUT_EXP_REG != 0xFFFFFFF1u) FAIL_AT(7, KF_OUT_EXP_REG);
  kf_setup();
  // x (4 x 1) element 2: an 18-bit word reads back sign-extended
  KF_MAT(KF_ID_X, 2, 0) = 0x0003FFFEu;
  if (KF_MAT(KF_ID_X, 2, 0) != 0xFFFFFFFEu) FAIL_AT(8, KF_MAT(KF_ID_X, 2, 0));
  kf_setup();
  // inputs wait in the TX FIFO until the step's IN operations take them
  kf_push(&kf_ol_in[0], KF_N_IN);
  if ((KF_TX_STATUS & 0xFFFFu) != 16u - KF_N_IN) FAIL_AT(9, KF_TX_STATUS);
  uint32_t st = kf_step_poll();
  if (st & KF_ST_ERRORS) FAIL_AT(10, st);
  if (KF_STEP_COUNT != 1) FAIL_AT(11, KF_STEP_COUNT);
  if (KF_CYCLES_LAST != KF_CYCLES) FAIL_AT(12, KF_CYCLES_LAST);
  if ((KF_TX_STATUS & 0xFFFFu) != 16u) FAIL_AT(13, KF_TX_STATUS);
  if ((KF_RX_STATUS & 0xFFFFu) != KF_N) FAIL_AT(14, KF_RX_STATUS);
  for (int j = 0; j < KF_N; j++) {
    int32_t x = (int32_t)KF_RX_DATA;
    if (x != kf_ol_x[j]) FAIL_AT(15, j);
    if (((KF_RX_STATUS & RX_ST_LAST_POPPED) != 0) != (j == KF_N - 1)) FAIL_AT(16, j);
  }
  if (KF_STATUS & KF_ST_DONE) FAIL_AT(17, KF_STATUS);   // cleared by kf_step_poll
  KF_SAT_COUNT = 0;
  if (KF_SAT_COUNT != 0) FAIL_AT(18, KF_SAT_COUNT);
  // an unused offset: SLVERR -> load access fault
  volatile uint32_t sink = REG32(KF_BASE + 0x024);
  (void)sink;
  if (faults != 1 || fault_cause != 5u || fault_addr != KF_BASE + 0x024) FAIL_AT(19, fault_cause);
  soc_puts("kf_regs: PASS\n");
  return 0;
}
