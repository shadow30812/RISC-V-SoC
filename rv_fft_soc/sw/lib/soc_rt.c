// soc_rt.c -- console through TIMER.CONSOLE, and the memory functions GCC may
// call even under -nostdlib.
#include "soc.h"

void soc_putc(char c) { TIMER_CONSOLE = (uint8_t)c; }

void soc_puts(const char *s) {
  while (*s) soc_putc(*s++);
}

void soc_puthex(uint32_t v) {
  for (int i = 28; i >= 0; i -= 4) soc_putc("0123456789abcdef"[(v >> i) & 15]);
}

void soc_putdec(int32_t v) {
  char buf[12];
  int n = 0;
  uint32_t u = v < 0 ? -(uint32_t)v : (uint32_t)v;
  do {
    buf[n++] = '0' + u % 10;
    u /= 10;
  } while (u);
  if (v < 0) soc_putc('-');
  while (n) soc_putc(buf[--n]);
}

void *memcpy(void *dst, const void *src, size_t n) {
  uint8_t *d = dst;
  const uint8_t *s = src;
  while (n--) *d++ = *s++;
  return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
  uint8_t *d = dst;
  const uint8_t *s = src;
  if (d < s) {
    while (n--) *d++ = *s++;
  } else {
    while (n--) d[n] = s[n];
  }
  return dst;
}

void *memset(void *dst, int c, size_t n) {
  uint8_t *d = dst;
  while (n--) *d++ = (uint8_t)c;
  return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
  const uint8_t *x = a, *y = b;
  for (; n; n--, x++, y++)
    if (*x != *y) return *x - *y;
  return 0;
}

#ifdef TRAPS
void _exit(int code) __attribute__((noreturn));

// Default trap handler of the precise-mode firmware (crt0.S trap_entry): any
// trap is unexpected unless a test supplies its own trap_handler. The run
// ends with FAIL code 0xE0 + (mcause & 0x1F) (0xE0 | 0x10 for an interrupt)
// and index = mepc[15:0], printed on the console with mtval.
__attribute__((weak)) uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  soc_puts("trap: mcause 0x");
  soc_puthex(mcause);
  soc_puts(" mepc 0x");
  soc_puthex(mepc);
  soc_puts(" mtval 0x");
  soc_puthex(mtval);
  soc_putc('\n');
  _exit(FAIL_CODE(0xE0 | (mcause & 0x0F) | ((mcause >> 27) & 0x10), mepc));
}
#endif

