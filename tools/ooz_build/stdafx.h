#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <stdint.h>

#if defined(__x86_64__) || defined(_M_X64)
  #include <x86intrin.h>
#elif defined(__aarch64__) || defined(_M_ARM64)
  #include "sse2neon.h"
#endif

typedef unsigned char byte;
typedef unsigned char uint8;
typedef unsigned int uint32;
typedef uint64_t uint64;
typedef int64_t int64;
typedef signed int int32;
typedef unsigned short uint16;
typedef signed short int16;
typedef unsigned int uint;

#ifndef _MSC_VER
  typedef unsigned long DWORD;
  static inline unsigned short _byteswap_ushort(unsigned short x) { return __builtin_bswap16(x); }
  static inline unsigned int _byteswap_ulong(unsigned int x) { return __builtin_bswap32(x); }
  static inline uint64_t _byteswap_uint64(uint64_t x) { return __builtin_bswap64(x); }
  static inline unsigned char _BitScanReverse(unsigned long *index, unsigned long mask) {
    if (mask == 0) return 0; *index = 31 - __builtin_clz(mask); return 1;
  }
  static inline unsigned char _BitScanForward(unsigned long *index, unsigned long mask) {
    if (mask == 0) return 0; *index = __builtin_ctz(mask); return 1;
  }
  #if !defined(__x86_64__)
    static inline uint32_t _rotl(uint32_t x, int n) { return (x << n) | (x >> (32 - n)); }
  #endif
  #define FORCEINLINE __attribute__((always_inline)) inline
  #define __forceinline __attribute__((always_inline)) inline
  #define __popcnt __builtin_popcount
  #define WINAPI
#endif
