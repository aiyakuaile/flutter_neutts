// Shims for two things the engine's AVX2 code expects that WebAssembly
// lacks. Written for this repo; the need for them was identified by the
// community neutts-voice-demo WASM build.
#pragma once

#include <cstdint>
#include <cstring>
#include <immintrin.h>

// 1. _mm_cvtps_ph (F16C float->half), which Emscripten does not provide.
// Scalar conversion, round-to-nearest-even, saturating to inf/zero like
// the hardware instruction. Only used on quantisation paths, not in the
// hot loops, so scalar is fine.
static inline uint16_t neutts_web_float_to_half(float f) {
    uint32_t x;
    std::memcpy(&x, &f, sizeof(x));
    const uint32_t sign = (x >> 16) & 0x8000u;
    const int exp = (int)((x >> 23) & 0xff) - 127;
    uint32_t mant = x & 0x7fffffu;
    if (exp == 128) {  // inf or NaN
        return (uint16_t)(sign | 0x7c00u | (mant ? 0x200u : 0u));
    }
    if (exp >= 16) return (uint16_t)(sign | 0x7c00u);  // overflow -> inf
    if (exp <= -25) return (uint16_t)sign;             // underflow -> zero
    if (exp < -14) {                                   // subnormal half
        mant |= 0x800000u;
        const int shift = -14 - exp;
        uint32_t half_mant = mant >> (13 + shift);
        const uint32_t rem = mant & ((1u << (13 + shift)) - 1u);
        const uint32_t halfway = 1u << (12 + shift);
        if (rem > halfway || (rem == halfway && (half_mant & 1u))) half_mant++;
        return (uint16_t)(sign | half_mant);
    }
    uint32_t half = sign | ((uint32_t)(exp + 15) << 10) | (mant >> 13);
    const uint32_t rem = mant & 0x1fffu;
    if (rem > 0x1000u || (rem == 0x1000u && (half & 1u))) half++;
    return (uint16_t)half;
}

static inline __m128i neutts_web_cvtps_ph(__m128 f) {
    alignas(16) float in[4];
    alignas(16) uint16_t out[8] = {};
    _mm_store_ps(in, f);
    for (int i = 0; i < 4; i++) out[i] = neutts_web_float_to_half(in[i]);
    return _mm_load_si128(reinterpret_cast<const __m128i *>(out));
}
#define _mm_cvtps_ph(f, rounding) neutts_web_cvtps_ph(f)

// 2. std::fma under Emscripten is a slow software emulation, and the
// engine's fast loops (which round twice via _mm256_fmadd_ps) are
// checked bit-for-bit against plain loops using std::fma. Making the
// plain loops round twice as well keeps the fast loops enabled.
inline float neutts_web_fma(float a, float b, float c) { return a * b + c; }
namespace std {
using ::neutts_web_fma;
}  // namespace std
#define fma neutts_web_fma
