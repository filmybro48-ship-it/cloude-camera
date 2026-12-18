#pragma once
#include <cstdint>

#pragma pack(push, 1)
struct PacketHeader { uint8_t type; uint8_t flags; uint16_t reserved; uint32_t length; };
// followed by width*height*3/2 bytes of tightly packed NV12
struct VcamFrameHeader { uint32_t magic; uint32_t width; uint32_t height; uint32_t reserved; uint64_t pts; };
#pragma pack(pop)

enum PacketType : uint8_t { PT_HELLO = 1, PT_VIDEO = 2, PT_CONTROL = 3 };

constexpr uint16_t kPhonePort = 5566;
constexpr uint16_t kVcamPort = 5577;          // loopback: app -> virtual camera source
constexpr uint32_t kVcamMagic = 0x314B4C4C;   // 'LLK1'

// {5D0F2E74-3B1C-4C46-9A7E-6A1E2C9B7F10}
#define LENSLINK_CLSID_STR L"{5D0F2E74-3B1C-4C46-9A7E-6A1E2C9B7F10}"
