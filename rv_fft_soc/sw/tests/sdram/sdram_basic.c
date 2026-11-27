// sdram_basic.c -- the SDRAM controller through the CPU (docs/sdram_integration.md section 5).
//
// INIT_DONE after power-up; VERSION and CAPABILITY against the generated header's values and the build's
// width (the same program runs on the x16 and the x32 build); 64 words written and read back through the
// window; an address walk: one word at offset 0 and at every power of two below the device size, plus
// the last word, each with its own value, all written before any is read back (an address bit the
// controller dropped or swapped would make two of them the same location); the counters: READS and
// WRITES count exactly the CPU's 8 + 8 single-beat accesses between CLEAR_COUNTERS and SNAPSHOT; and the
// first word beyond the device: SLVERR, which the precise core turns into a load / store access fault
// (mcause 5 / 7, mtval = the address), with STATUS.ERR_RANGE set until written 1.
// The CPU's window is word-only (RV32I's MMIO contract has no byte strobes), so byte writes are covered
// by the controller's own regression (deps/sdram_ctrl), not here.
#define SDRAM_TEST "sdram_basic"
#include "sdram_common.h"

int main(void) {
  uint32_t polls = sdram_wait_init(SDRAM_INIT_POLLS);
  if (!polls) FAIL_AT(1, SDRAM_REG(STATUS));
  if (SDRAM_REG(VERSION) != SDRAM_CTRL_REGS__VERSION__VALUE_reset) FAIL_AT(2, SDRAM_REG(VERSION));
  uint32_t cap = SDRAM_REG(CAPABILITY);
  uint32_t dq = SDRAM_FIELD(cap, CAPABILITY, DQ_WIDTH);
  if (dq != 16u && dq != 32u) FAIL_AT(3, dq);
  if (SDRAM_FIELD(cap, CAPABILITY, BANK_BITS) != 2u || SDRAM_FIELD(cap, CAPABILITY, ROW_BITS) != 13u ||
      SDRAM_FIELD(cap, CAPABILITY, COL_BITS) != 9u)
    FAIL_AT(4, cap);
  if (SDRAM_FIELD(cap, CAPABILITY, RQ_LOG2) != (dq == 16u ? 4u : 3u)) FAIL_AT(5, cap);
  uint32_t bytes = sdram_bytes();
  if (bytes != (dq == 16u ? (32u << 20) : (64u << 20))) FAIL_AT(6, bytes);
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(7, SDRAM_REG(STATUS));

  // a block of words
  for (uint32_t i = 0; i < 64; i++) SDRAM_WORD(0x1000u + 4u * i) = 0xA5000000u ^ (i * 0x01010101u);
  for (uint32_t i = 0; i < 64; i++)
    if (SDRAM_WORD(0x1000u + 4u * i) != (0xA5000000u ^ (i * 0x01010101u))) FAIL_AT(8, i);

  // address walk: offsets 2^m for m = 2 .. log2(bytes) - 1, offset 0 and the last word
  uint32_t m_top = 0;
  while ((4u << m_top) < bytes) m_top++;          // 4 << m_top == bytes
  SDRAM_WORD(0) = 0x5A5A0000u;
  for (uint32_t m = 2; m < m_top + 2; m++) SDRAM_WORD(1u << m) = 0x5A000000u | m;
  SDRAM_WORD(bytes - 4u) = 0x5AFFFFFFu;
  if (SDRAM_WORD(0) != 0x5A5A0000u) FAIL_AT(9, 0);
  for (uint32_t m = 2; m < m_top + 2; m++)
    if (SDRAM_WORD(1u << m) != (0x5A000000u | m)) FAIL_AT(9, m);
  if (SDRAM_WORD(bytes - 4u) != 0x5AFFFFFFu) FAIL_AT(9, 99);

  // counters: exactly the accesses between CLEAR_COUNTERS and SNAPSHOT
  sdram_clear_counters();
  for (uint32_t i = 0; i < 8; i++) SDRAM_WORD(0x2000u + 4u * i) = i;
  uint32_t sum = 0;
  for (uint32_t i = 0; i < 8; i++) sum += SDRAM_WORD(0x2000u + 4u * i);
  sdram_snapshot();
  if (sum != 28u) FAIL_AT(10, sum);
  if (SDRAM_CTR(READS) != 8u) FAIL_AT(11, SDRAM_CTR(READS));
  if (SDRAM_CTR(WRITES) != 8u) FAIL_AT(12, SDRAM_CTR(WRITES));
  if (SDRAM_CTR(REFS) == 0u && SDRAM_CTR(EN_CYC) > 2000u) FAIL_AT(13, SDRAM_CTR(EN_CYC));   // tREFI: 975 cycles

  // beyond the device: SLVERR -> access fault, STATUS.ERR_RANGE
  volatile uint32_t sink = SDRAM_WORD(bytes);
  (void)sink;
  if (faults != 1 || fault_cause != 5u || fault_addr != SDRAM_WIN_BASE + bytes) FAIL_AT(14, fault_cause);
  if (!(SDRAM_REG(STATUS) & SDRAM_BIT(STATUS, ERR_RANGE))) FAIL_AT(15, SDRAM_REG(STATUS));
  SDRAM_REG(STATUS) = SDRAM_ST_ERRORS;
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(16, SDRAM_REG(STATUS));
  SDRAM_WORD(0x0FFFFFFCu) = 1u;                    // the window's last word: beyond either device
  if (faults != 2 || fault_cause != 7u || fault_addr != SDRAM_WIN_BASE + 0x0FFFFFFCu) FAIL_AT(17, fault_cause);
  SDRAM_REG(STATUS) = SDRAM_ST_ERRORS;
  if (TIMER_BUS_ERR & (BUS_ERR_WDT | BUS_ERR_ORPHAN)) FAIL_AT(18, TIMER_BUS_ERR);
  // the data written before the errors is intact
  if (SDRAM_WORD(bytes - 4u) != 0x5AFFFFFFu) FAIL_AT(19, 0);

  soc_puts(SDRAM_TEST ": dq ");
  soc_putdec((int32_t)dq);
  soc_puts(" init polls ");
  soc_putdec((int32_t)polls);
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
