// Minimal runtime for C firmware on the RV32I core (tb_core.v MMIO map).
#ifndef RT_H
#define RT_H

#include <stddef.h>
#include <stdint.h>

#define MMIO_SCRATCH ((volatile uint32_t *)0x80000000u)  // 64 words
#define MMIO_TOHOST  (*(volatile uint32_t *)0x80001000u)
#define MMIO_CONSOLE (*(volatile uint32_t *)0x80001004u)
#define MMIO_CYCLE   (*(volatile uint32_t *)0x80001008u)  // not architectural: the ISS reads 0

void _exit(int code) __attribute__((noreturn));
void rt_putc(char c);
void rt_puts(const char *s);
void rt_puthex(uint32_t v);
void rt_putdec(int32_t v);

void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);

#ifdef TRAPS
// called by crt0.S trap_entry with the trap CSRs; returns the address to resume at
uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval);
#endif

#endif
