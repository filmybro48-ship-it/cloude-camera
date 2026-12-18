#pragma once
// Aspect-fit (letterboxed) nearest-neighbour NV12 scaler. Both buffers are tightly packed.
#include <algorithm>
#include <cstdint>
#include <cstring>

inline void Nv12FitScale(const uint8_t* src, uint32_t sw, uint32_t sh, uint8_t* dst, uint32_t dw, uint32_t dh) {
    if (sw == dw && sh == dh) { memcpy(dst, src, (size_t)dw * dh * 3 / 2); return; }
    const uint8_t* sY = src;
    const uint8_t* sUV = src + (size_t)sw * sh;
    uint8_t* dY = dst;
    uint8_t* dUV = dst + (size_t)dw * dh;
    memset(dY, 16, (size_t)dw * dh);
    memset(dUV, 128, (size_t)dw * dh / 2);
    double scale = std::min((double)dw / sw, (double)dh / sh);
    uint32_t ow = ((uint32_t)(sw * scale)) & ~1u, oh = ((uint32_t)(sh * scale)) & ~1u;
    uint32_t ox = ((dw - ow) / 2) & ~1u, oy = ((dh - oh) / 2) & ~1u;
    for (uint32_t y = 0; y < oh; ++y) {
        uint32_t sy = std::min<uint32_t>(sh - 1, (uint32_t)(y / scale));
        for (uint32_t x = 0; x < ow; ++x)
            dY[(size_t)(oy + y) * dw + ox + x] = sY[(size_t)sy * sw + std::min<uint32_t>(sw - 1, (uint32_t)(x / scale))];
    }
    for (uint32_t y = 0; y < oh / 2; ++y) {
        uint32_t sy = std::min<uint32_t>(sh / 2 - 1, (uint32_t)(y / scale));
        for (uint32_t x = 0; x < ow / 2; ++x) {
            uint32_t sx = std::min<uint32_t>(sw / 2 - 1, (uint32_t)(x / scale));
            const uint8_t* s = sUV + (size_t)sy * sw + sx * 2;
            uint8_t* d = dUV + (size_t)((oy / 2) + y) * dw + ox + x * 2;
            d[0] = s[0]; d[1] = s[1];
        }
    }
}
