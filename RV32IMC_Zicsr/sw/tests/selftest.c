// C self-test: the code GCC generates for RV32I, checked case by case.
// main returns the number of the first failing case (0 = all pass), which
// crt0.S reports through TOHOST.
#include "rt.h"

#define CHECK(n, cond)                 \
  do {                                 \
    if (!(cond)) {                     \
      rt_puts("selftest: FAIL case "); \
      rt_putdec(n);                    \
      rt_putc('\n');                   \
      return n;                        \
    }                                  \
  } while (0)

// .data, .bss and .rodata (all in data RAM)
static int32_t init_data[4] = {1, -2, 3, -4};
static uint32_t zero_bss[16];
static const char rodata_str[] = "rv32i";

// volatile operands keep GCC from folding the arithmetic at compile time
static volatile int32_t va = -123456789, vb = 1000;
static volatile uint32_t vu = 0xF0000001u;
static volatile int64_t vll = -0x123456789LL;

struct pair {
  int16_t a;
  uint8_t b;
  int32_t c;
};

static int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static int op_add(int a, int b) { return a + b; }
static int op_sub(int a, int b) { return a - b; }
static int op_xor(int a, int b) { return a ^ b; }
static int (*const ops[])(int, int) = {op_add, op_sub, op_xor};

// dense switch: GCC emits a jump table (a load and a JALR)
static int classify(unsigned k) {
  switch (k) {
    case 0: return 11;
    case 1: return 22;
    case 2: return 33;
    case 3: return 44;
    case 4: return 55;
    case 5: return 66;
    case 6: return 77;
    default: return -1;
  }
}

static void isort(int16_t *v, int n) {
  for (int i = 1; i < n; i++) {
    int16_t x = v[i];
    int j = i - 1;
    while (j >= 0 && v[j] > x) {
      v[j + 1] = v[j];
      j--;
    }
    v[j + 1] = x;
  }
}

int main(void) {
  // 1-3: start-up state
  CHECK(1, init_data[0] == 1 && init_data[1] == -2 && init_data[3] == -4);
  for (int i = 0; i < 16; i++) CHECK(2, zero_bss[i] == 0);
  CHECK(3, rodata_str[0] == 'r' && rodata_str[4] == 'i' && rodata_str[5] == 0);

  // 4-9: libgcc multiply / divide (RV32I has no M extension)
  CHECK(4, (uint32_t)va * (uint32_t)vb == 0x4166E5F8u && (va / 1000) * vb == -123456000);
  CHECK(5, va / vb == -123456 && va % vb == -789);
  CHECK(6, vu / 7u == 0x22492492u && vu % 7u == 3u);
  CHECK(7, (int32_t)vu >> 4 == (int32_t)0xFF000000 && vu >> 4 == 0x0F000000u);
  CHECK(8, vll * 3 == -0x369D0369BLL && vll / 1000 == -4886718);
  CHECK(9, (uint64_t)vll >> 36 == 0xFFFFFFFu && ((uint64_t)vll << 8) == (uint64_t)-0x12345678900LL);

  // 10-12: byte / halfword data and structure copies
  int8_t sb[8];
  uint16_t sh[4];
  for (int i = 0; i < 8; i++) sb[i] = (int8_t)(0x7C + i * 2);  // wraps past 127
  for (int i = 0; i < 4; i++) sh[i] = (uint16_t)(0xFFF0u + i * 8);
  CHECK(10, sb[0] == 124 && sb[2] == -128 && sb[7] == -118);
  CHECK(11, sh[1] == 0xFFF8u && sh[2] == 0x0000u && sh[3] == 0x0008u);
  struct pair p = {-3, 200, 0x12345678}, q;
  q = p;
  CHECK(12, q.a == -3 && q.b == 200 && q.c == 0x12345678 && memcmp(&p, &q, sizeof p) == 0);

  // 13-15: calls, indirect calls, jump tables
  CHECK(13, fib(15) == 610);
  CHECK(14, ops[0](7, 5) == 12 && ops[1](7, 5) == 2 && ops[2](7, 5) == 2);
  int sum = 0;
  for (unsigned k = 0; k < 9; k++) sum += classify(k);
  CHECK(15, sum == 11 + 22 + 33 + 44 + 55 + 66 + 77 - 2);

  // 16: a data-dependent loop nest
  int16_t v[12] = {5, -3, 300, 0, -32768, 7, 7, 32767, -1, 2, 100, -100};
  isort(v, 12);
  for (int i = 1; i < 12; i++) CHECK(16, v[i - 1] <= v[i]);
  CHECK(16, v[0] == -32768 && v[11] == 32767);

  // 17: memset / memmove through the runtime
  char buf[16];
  memset(buf, 'x', sizeof buf);
  memcpy(buf, "abcdef", 6);
  memmove(buf + 2, buf, 6);  // overlapping
  CHECK(17, memcmp(buf, "ababcdefxx", 10) == 0);

  rt_puts("selftest: PASS\n");
  return 0;
}
