// Runtime support: console output and the memory functions GCC may call
// even under -nostdlib (structure copies and initialisers).
#include "rt.h"

void rt_putc(char c) { MMIO_CONSOLE = (uint8_t)c; }

void rt_puts(const char *s) {
  while (*s) rt_putc(*s++);
}

void rt_puthex(uint32_t v) {
  for (int i = 28; i >= 0; i -= 4) rt_putc("0123456789abcdef"[(v >> i) & 15]);
}

void rt_putdec(int32_t v) {
  char buf[12];
  int n = 0;
  uint32_t u = v < 0 ? -(uint32_t)v : (uint32_t)v;
  do {
    buf[n++] = '0' + u % 10;  // __umodsi3 / __udivsi3 from libgcc
    u /= 10;
  } while (u);
  if (v < 0) rt_putc('-');
  while (n) rt_putc(buf[--n]);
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
// Default trap handler (precise-mode builds, see crt0.S): any trap is a failure,
// fail code 100 + mcause (a program that expects traps defines its own).
__attribute__((weak)) uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  (void)mepc;
  (void)mtval;
  _exit(100 + (int)(mcause & 0xFF));
}
#endif
