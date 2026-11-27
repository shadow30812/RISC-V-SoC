// CRC-32 (IEEE 802.3, reflected, polynomial 0xEDB88320): a bitwise version
// and a table-driven version built at run time must both give the standard
// check value for "123456789" and agree on a pseudo-random buffer.
#include "rt.h"

static uint32_t table[256];  // .bss: 1 KB
static uint8_t buf[512];

static uint32_t crc_bitwise(const uint8_t *p, int n) {
  uint32_t c = 0xFFFFFFFFu;
  while (n--) {
    c ^= *p++;
    for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
  }
  return ~c;
}

static uint32_t crc_table(const uint8_t *p, int n) {
  uint32_t c = 0xFFFFFFFFu;
  while (n--) c = table[(c ^ *p++) & 0xFF] ^ (c >> 8);
  return ~c;
}

int main(void) {
  for (uint32_t i = 0; i < 256; i++) {
    uint32_t c = i;
    for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
    table[i] = c;
  }
  static const char check[] = "123456789";
  if (crc_bitwise((const uint8_t *)check, 9) != 0xCBF43926u) return 1;
  if (crc_table((const uint8_t *)check, 9) != 0xCBF43926u) return 2;
  uint32_t x = 0x12345678u;  // xorshift32
  for (int i = 0; i < (int)sizeof buf; i++) {
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    buf[i] = (uint8_t)x;
  }
  uint32_t a = crc_bitwise(buf, sizeof buf), b = crc_table(buf, sizeof buf);
  if (a != b) return 3;
  MMIO_SCRATCH[0] = a;  // checked against the ISS by the commit trace
  rt_puts("crc32: ");
  rt_puthex(a);
  rt_putc('\n');
  return 0;
}
