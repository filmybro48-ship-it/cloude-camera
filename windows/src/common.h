#pragma once
#include <cstdint>

#pragma pack(push, 1)
struct PacketHeader { uint8_t type; uint8_t flags; uint16_t reserved; uint32_t length; };
// followed by width*height*3/2 bytes of tightly packed NV12
struct VcamFrameHeader { uint32_t magic; uint32_t width; uint32_t height; uint32_t reserved; uint64_t pts; };
#pragma pack(pop)

enum PacketType : uint8_t { PT_HELLO = 1, PT_VIDEO = 2, PT_CONTROL = 3, PT_STATE = 4 };

constexpr uint16_t kPhonePort = 5586;
constexpr uint16_t kVcamPort = 5587;          // loopback: app -> virtual camera source
constexpr uint32_t kVcamMagic = 0x314B4C4C;   // 'LLK1'

// {1C72C19C-2506-41E8-8CF3-DE18D22EAF4F}
#define CLOUDECAM_CLSID_STR L"{1C72C19C-2506-41E8-8CF3-DE18D22EAF4F}"
