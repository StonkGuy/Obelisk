#include "rs_gf256_neon.h"

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>

void rs_gf256_xor_neon(uint8_t * __restrict dst,
                       const uint8_t * __restrict src,
                       size_t len,
                       const uint8_t * __restrict lo_tbl,
                       const uint8_t * __restrict hi_tbl)
{
    if (len == 0) {
        return;
    }
    const uint8x16_t t_lo = vld1q_u8(lo_tbl);
    const uint8x16_t t_hi = vld1q_u8(hi_tbl);
    const uint8x16_t lo_mask = vdupq_n_u8(0x0F);
    size_t i = 0;

    for (; i + 64 <= len; i += 64) {
        uint8x16_t s0 = vld1q_u8(src + i);
        uint8x16_t s1 = vld1q_u8(src + i + 16);
        uint8x16_t s2 = vld1q_u8(src + i + 32);
        uint8x16_t s3 = vld1q_u8(src + i + 48);

        uint8x16_t p0 = veorq_u8(vqtbl1q_u8(t_lo, vandq_u8(s0, lo_mask)), vqtbl1q_u8(t_hi, vshrq_n_u8(s0, 4)));
        uint8x16_t p1 = veorq_u8(vqtbl1q_u8(t_lo, vandq_u8(s1, lo_mask)), vqtbl1q_u8(t_hi, vshrq_n_u8(s1, 4)));
        uint8x16_t p2 = veorq_u8(vqtbl1q_u8(t_lo, vandq_u8(s2, lo_mask)), vqtbl1q_u8(t_hi, vshrq_n_u8(s2, 4)));
        uint8x16_t p3 = veorq_u8(vqtbl1q_u8(t_lo, vandq_u8(s3, lo_mask)), vqtbl1q_u8(t_hi, vshrq_n_u8(s3, 4)));

        vst1q_u8(dst + i,      veorq_u8(vld1q_u8(dst + i),      p0));
        vst1q_u8(dst + i + 16, veorq_u8(vld1q_u8(dst + i + 16), p1));
        vst1q_u8(dst + i + 32, veorq_u8(vld1q_u8(dst + i + 32), p2));
        vst1q_u8(dst + i + 48, veorq_u8(vld1q_u8(dst + i + 48), p3));
    }

    for (; i + 16 <= len; i += 16) {
        uint8x16_t s = vld1q_u8(src + i);
        uint8x16_t p = veorq_u8(vqtbl1q_u8(t_lo, vandq_u8(s, lo_mask)), vqtbl1q_u8(t_hi, vshrq_n_u8(s, 4)));
        vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), p));
    }

    for (; i < len; ++i) {
        uint8_t b = src[i];
        dst[i] ^= lo_tbl[b & 0x0F] ^ hi_tbl[b >> 4];
    }
}
#else
void rs_gf256_xor_neon(uint8_t * __restrict dst,
                       const uint8_t * __restrict src,
                       size_t len,
                       const uint8_t * __restrict lo_tbl,
                       const uint8_t * __restrict hi_tbl)
{
    for (size_t i = 0; i < len; ++i) {
        uint8_t b = src[i];
        dst[i] ^= lo_tbl[b & 0x0F] ^ hi_tbl[b >> 4];
    }
}
#endif
