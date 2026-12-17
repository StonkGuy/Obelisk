#ifndef RS_GF256_NEON_H
#define RS_GF256_NEON_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Computes dst[i] ^= gf256_mul(coeff, src[i]) for i in 0..<len using split 4-bit nibble tables
/// lo_tbl[x & 0x0F] ^ hi_tbl[x >> 4], accelerated with ARM64 NEON vqtbl1q_u8.
void rs_gf256_xor_neon(uint8_t * __restrict dst,
                       const uint8_t * __restrict src,
                       size_t len,
                       const uint8_t * __restrict lo_tbl,
                       const uint8_t * __restrict hi_tbl);

#ifdef __cplusplus
}
#endif

#endif
